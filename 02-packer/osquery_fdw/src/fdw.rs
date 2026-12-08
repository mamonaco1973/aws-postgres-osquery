// =============================================================================
// fdw.rs: the foreign data wrapper callbacks
// =============================================================================
// Planning
//   GetForeignRelSize  fixed row estimate (osquery keeps no statistics)
//   GetForeignPaths    a plain scan path, plus parameterized paths on the
//                      table's REQUIRED columns. A plain scan that leaves
//                      every required column unconstrained gets a
//                      prohibitive cost, so for
//                        processes p JOIN hash h ON h.path = p.path
//                      the planner picks a nested loop that runs one osquery
//                      query per outer row with the path filled in, instead
//                      of a scan osquery would reject.
//   GetForeignPlan     picks the columns the query reads and translates what
//                      it can of the WHERE clause (deparse.rs). Every
//                      condition is also kept as a local filter.
//                      LIMIT and ORDER BY are never pushed: with joins or
//                      unpushed filters a remote LIMIT gives wrong answers.
// Execution
//   BeginForeignScan   options, per-column input functions, run-time values
//   IterateForeignScan runs the osquery SQL on the first call (and again
//                      after a rescan with new parameter values), then
//                      returns one row per call
//   ExplainForeignScan shows the SQL sent to osquery
// Import
//   ImportForeignSchema  one CREATE FOREIGN TABLE per active osquery table,
//                        from the table plugin's own column list
// =============================================================================

use std::collections::HashMap;
use std::ffi::{c_char, c_int, c_void, CStr, CString};
use std::time::Duration;

use pgrx::pg_sys;
use pgrx::prelude::*;
use pgrx::{is_a, PgMemoryContexts};

use crate::client::{OsqRow, OsqueryClient};
use crate::deparse::{family, like_ok, literal, strip_relabel, Cond, Deparser, Family};

pub const DEFAULT_SOCKET: &str = "/var/osquery/osquery.em";
pub const DEFAULT_TIMEOUT_SECS: u64 = 30;

// Planner estimates. osquery has no statistics: 1000 rows for a full table,
// 10 for one probe of a parameterized scan. Most of the cost is up front
// (osquery builds the whole result before sending it).
const EST_ROWS: f64 = 1000.0;
const EST_PARAM_ROWS: f64 = 10.0;
const STARTUP_COST: f64 = 100.0;
// A scan osquery would refuse ("queried without a required column"). Kept
// as a path, so a query with no alternative still runs and gets osquery's
// own error message rather than a planner failure.
const REFUSED_COST: f64 = 1.0e10;

// osquery ColumnOptions bits (osquery/core/sql/column.h)
const OPT_REQUIRED: i64 = 2;
const OPT_HIDDEN: i64 = 16;

// =============================================================================
// Small helpers around PostgreSQL C structures
// =============================================================================

/// Pointers held by a PostgreSQL List (NIL is an empty Vec).
pub(crate) unsafe fn list_ptrs(list: *mut pg_sys::List) -> Vec<*mut c_void> {
    if list.is_null() {
        return Vec::new();
    }
    let n = (*list).length as usize;
    (0..n)
        .map(|i| (*(*list).elements.add(i)).ptr_value)
        .collect()
}

/// DefElem options (server or table) as a map.
pub(crate) unsafe fn options_map(list: *mut pg_sys::List) -> HashMap<String, String> {
    let mut map = HashMap::new();
    for p in list_ptrs(list) {
        let d = p as *mut pg_sys::DefElem;
        let name = CStr::from_ptr((*d).defname).to_string_lossy().into_owned();
        let val = CStr::from_ptr(pg_sys::defGetString(d))
            .to_string_lossy()
            .into_owned();
        map.insert(name, val);
    }
    map
}

pub(crate) unsafe fn cstr(p: *const c_char) -> String {
    if p.is_null() {
        String::new()
    } else {
        CStr::from_ptr(p).to_string_lossy().into_owned()
    }
}

/// palloc'd copy of a Rust string, for nodes that outlive this call.
unsafe fn pstr(s: &str) -> *mut c_char {
    let c = CString::new(s.replace('\0', "")).unwrap();
    pg_sys::pstrdup(c.as_ptr())
}

/// Double-quoted identifier, valid in both PostgreSQL and SQLite.
pub(crate) fn quote_ident(s: &str) -> String {
    format!("\"{}\"", s.replace('"', "\"\""))
}

/// Single-quoted string literal, valid in both PostgreSQL and SQLite.
pub(crate) fn quote_lit(s: &str) -> String {
    format!("'{}'", s.replace('\'', "''"))
}

/// Socket path and timeout from a foreign server's options.
pub(crate) fn server_settings(opts: &HashMap<String, String>) -> (String, Duration) {
    let socket = opts
        .get("socket")
        .cloned()
        .unwrap_or_else(|| DEFAULT_SOCKET.into());
    let secs = opts
        .get("timeout")
        .and_then(|t| t.parse::<u64>().ok())
        .unwrap_or(DEFAULT_TIMEOUT_SECS);
    (socket, Duration::from_secs(secs))
}

/// Connect and run one osquery statement, raising a PostgreSQL ERROR on
/// failure.
pub(crate) fn run_osquery(socket: &str, timeout: Duration, sql: &str) -> Vec<OsqRow> {
    let mut client = match OsqueryClient::connect(socket, timeout) {
        Ok(c) => c,
        Err(e) => error!("{e}"),
    };
    match client.query(sql) {
        Ok(rows) => rows,
        Err(e) => error!("{e} (osquery SQL: {sql})"),
    }
}

/// osquery table name and REQUIRED columns from the foreign table options.
unsafe fn table_options(rel_oid: pg_sys::Oid) -> (String, Vec<String>) {
    let ft = pg_sys::GetForeignTable(rel_oid);
    let mut opts = options_map((*ft).options);
    let table = opts
        .remove("table")
        .unwrap_or_else(|| cstr(pg_sys::get_rel_name(rel_oid)));
    let required = opts
        .remove("required")
        .map(|r| {
            r.split(',')
                .map(|s| s.trim().to_string())
                .filter(|s| !s.is_empty())
                .collect()
        })
        .unwrap_or_default();
    (table, required)
}

// =============================================================================
// Handler: the FdwRoutine PostgreSQL asks for
// =============================================================================

pub(crate) unsafe fn fdw_routine() -> pg_sys::Datum {
    let mut r = PgBox::<pg_sys::FdwRoutine>::alloc_node(pg_sys::NodeTag::T_FdwRoutine);
    r.GetForeignRelSize = Some(get_foreign_rel_size);
    r.GetForeignPaths = Some(get_foreign_paths);
    r.GetForeignPlan = Some(get_foreign_plan);
    r.BeginForeignScan = Some(begin_foreign_scan);
    r.IterateForeignScan = Some(iterate_foreign_scan);
    r.ReScanForeignScan = Some(rescan_foreign_scan);
    r.EndForeignScan = Some(end_foreign_scan);
    r.ExplainForeignScan = Some(explain_foreign_scan);
    r.ImportForeignSchema = Some(import_foreign_schema);
    pg_sys::Datum::from(r.into_pg())
}

// =============================================================================
// Planning
// =============================================================================

#[pg_guard]
extern "C-unwind" fn get_foreign_rel_size(
    _root: *mut pg_sys::PlannerInfo,
    baserel: *mut pg_sys::RelOptInfo,
    _foreigntableid: pg_sys::Oid,
) {
    unsafe { (*baserel).rows = EST_ROWS };
}

/// Does `clause` constrain one of the `required` columns in a way osquery
/// accepts?
unsafe fn constrains_required(
    root: *mut pg_sys::PlannerInfo,
    baserel: *mut pg_sys::RelOptInfo,
    rel_oid: pg_sys::Oid,
    required: &[String],
    clause: *mut pg_sys::Node,
) -> bool {
    let mut d = Deparser {
        root,
        relid: (*baserel).relid,
        rel_oid,
        params: Vec::new(),
    };
    match d.clause(clause) {
        Some(c) => c.satisfies_required() && required.iter().any(|r| r == c.col()),
        None => false,
    }
}

/// generate_implied_equalities_for_column callback: is this equivalence
/// member the column whose attnum is in `arg`?
#[pg_guard]
unsafe extern "C-unwind" fn ec_member_is_column(
    _root: *mut pg_sys::PlannerInfo,
    rel: *mut pg_sys::RelOptInfo,
    _ec: *mut pg_sys::EquivalenceClass,
    em: *mut pg_sys::EquivalenceMember,
    arg: *mut c_void,
) -> bool {
    let n = strip_relabel((*em).em_expr as *mut pg_sys::Node);
    if n.is_null() || !is_a(n, pg_sys::NodeTag::T_Var) {
        return false;
    }
    let v = n as *mut pg_sys::Var;
    (*v).varno as pg_sys::Index == (*rel).relid
        && (*v).varlevelsup == 0
        && (*v).varattno == *(arg as *const pg_sys::AttrNumber)
}

#[pg_guard]
extern "C-unwind" fn get_foreign_paths(
    root: *mut pg_sys::PlannerInfo,
    baserel: *mut pg_sys::RelOptInfo,
    foreigntableid: pg_sys::Oid,
) {
    unsafe {
        let (_, required) = table_options(foreigntableid);

        // ---------------------------------------------------------------------
        // Plain scan. Parameterized only by LATERAL references, if any.
        // ---------------------------------------------------------------------
        let satisfied = required.is_empty()
            || list_ptrs((*baserel).baserestrictinfo).into_iter().any(|p| {
                let ri = p as *mut pg_sys::RestrictInfo;
                constrains_required(
                    root,
                    baserel,
                    foreigntableid,
                    &required,
                    (*ri).clause.cast(),
                )
            });
        let rows = (*baserel).rows;
        let startup = if satisfied {
            STARTUP_COST
        } else {
            REFUSED_COST
        };
        let path = pg_sys::create_foreignscan_path(
            root,
            baserel,
            std::ptr::null_mut(),
            rows,
            0,
            startup,
            startup + rows * 0.01,
            std::ptr::null_mut(), // no pathkeys: PostgreSQL sorts
            (*baserel).lateral_relids,
            std::ptr::null_mut(),
            std::ptr::null_mut(),
            std::ptr::null_mut(),
        );
        pg_sys::add_path(baserel, path as *mut pg_sys::Path);

        if required.is_empty() || satisfied {
            // Nothing a nested loop could add: osquery builds the table the
            // same way either way, and one hash join beats N osquery calls.
            return;
        }

        // ---------------------------------------------------------------------
        // Parameterized scans: a join condition on a required column, taken
        // from plain join clauses and from equivalence classes (where
        // PostgreSQL keeps a.x = b.y joins).
        // ---------------------------------------------------------------------
        let mut candidates: Vec<*mut pg_sys::RestrictInfo> = Vec::new();
        for p in list_ptrs((*baserel).joininfo) {
            let ri = p as *mut pg_sys::RestrictInfo;
            if pg_sys::join_clause_is_movable_to(ri, baserel)
                && constrains_required(
                    root,
                    baserel,
                    foreigntableid,
                    &required,
                    (*ri).clause.cast(),
                )
            {
                candidates.push(ri);
            }
        }
        if (*baserel).has_eclass_joins {
            for col in &required {
                let name = CString::new(col.as_str()).unwrap();
                let mut attnum: pg_sys::AttrNumber =
                    pg_sys::get_attnum(foreigntableid, name.as_ptr());
                if attnum <= 0 {
                    continue;
                }
                let list = pg_sys::generate_implied_equalities_for_column(
                    root,
                    baserel,
                    Some(ec_member_is_column),
                    &mut attnum as *mut pg_sys::AttrNumber as *mut c_void,
                    (*baserel).lateral_referencers,
                );
                for p in list_ptrs(list) {
                    let ri = p as *mut pg_sys::RestrictInfo;
                    if pg_sys::join_clause_is_movable_to(ri, baserel) {
                        candidates.push(ri);
                    }
                }
            }
        }

        for ri in candidates {
            let mut outer = pg_sys::bms_union((*ri).clause_relids, (*baserel).lateral_relids);
            outer = pg_sys::bms_del_member(outer, (*baserel).relid as c_int);
            if outer.is_null() {
                continue;
            }
            // Registers the clause with this parameterization; the plan's
            // scan_clauses will then include it.
            pg_sys::get_baserel_parampathinfo(root, baserel, outer);
            let path = pg_sys::create_foreignscan_path(
                root,
                baserel,
                std::ptr::null_mut(),
                EST_PARAM_ROWS,
                0,
                STARTUP_COST,
                STARTUP_COST + EST_PARAM_ROWS * 0.01,
                std::ptr::null_mut(),
                outer,
                std::ptr::null_mut(),
                std::ptr::null_mut(),
                std::ptr::null_mut(),
            );
            pg_sys::add_path(baserel, path as *mut pg_sys::Path);
        }
    }
}

/// Attribute numbers (1-based) the scan must return: the target list plus
/// every column the local filters read.
unsafe fn used_attnums(
    baserel: *mut pg_sys::RelOptInfo,
    clauses: *mut pg_sys::List,
    natts: usize,
) -> Vec<usize> {
    let relid = (*baserel).relid;
    let mut bms: *mut pg_sys::Bitmapset = std::ptr::null_mut();
    pg_sys::pull_varattnos(
        (*(*baserel).reltarget).exprs as *mut pg_sys::Node,
        relid,
        &mut bms,
    );
    pg_sys::pull_varattnos(clauses as *mut pg_sys::Node, relid, &mut bms);
    let mut out = Vec::new();
    let mut m = -1;
    loop {
        m = pg_sys::bms_next_member(bms, m);
        if m < 0 {
            break;
        }
        let attno = m + pg_sys::FirstLowInvalidHeapAttributeNumber;
        if attno == 0 {
            // Whole-row reference (SELECT t FROM t): every column.
            return (1..=natts).collect();
        }
        if attno > 0 {
            out.push(attno as usize);
        }
    }
    out
}

#[pg_guard]
extern "C-unwind" fn get_foreign_plan(
    root: *mut pg_sys::PlannerInfo,
    baserel: *mut pg_sys::RelOptInfo,
    foreigntableid: pg_sys::Oid,
    _best_path: *mut pg_sys::ForeignPath,
    tlist: *mut pg_sys::List,
    scan_clauses: *mut pg_sys::List,
    outer_plan: *mut pg_sys::Plan,
) -> *mut pg_sys::ForeignScan {
    unsafe {
        let relid = (*baserel).relid;
        let (table, _) = table_options(foreigntableid);

        // Column names, None for dropped columns.
        let rel = pg_sys::table_open(foreigntableid, pg_sys::NoLock as pg_sys::LOCKMODE);
        let tupdesc = (*rel).rd_att;
        let natts = (*tupdesc).natts as usize;
        let mut names: Vec<Option<String>> = Vec::with_capacity(natts);
        for i in 0..natts {
            let a = pg_sys::TupleDescAttr(tupdesc, i as c_int);
            names.push(if (*a).attisdropped {
                None
            } else {
                Some(cstr((*a).attname.data.as_ptr()))
            });
        }
        pg_sys::table_close(rel, pg_sys::NoLock as pg_sys::LOCKMODE);

        // All conditions stay as local filters (PostgreSQL rechecks them);
        // the translatable ones are also sent to osquery. For a
        // parameterized path this includes the join condition.
        let clauses = pg_sys::extract_actual_clauses(scan_clauses, false);
        let mut d = Deparser {
            root,
            relid,
            rel_oid: foreigntableid,
            params: Vec::new(),
        };
        let conds: Vec<Cond> = list_ptrs(clauses)
            .into_iter()
            .filter_map(|c| d.clause(c.cast()))
            .collect();

        let mut attnums: Vec<usize> = used_attnums(baserel, clauses, natts)
            .into_iter()
            .filter(|&n| names[n - 1].is_some())
            .collect();
        if attnums.is_empty() {
            // count(*) and friends read no column, but osquery needs one.
            if let Some(first) = names.iter().position(|n| n.is_some()) {
                attnums.push(first + 1);
            }
        }
        let cols: Vec<String> = attnums
            .iter()
            .map(|&n| quote_ident(names[n - 1].as_ref().unwrap()))
            .collect();
        let head = format!("SELECT {} FROM {}", cols.join(", "), quote_ident(&table));

        // fdw_private: [head, attnums, cond...] as String nodes.
        let csv = attnums
            .iter()
            .map(|n| n.to_string())
            .collect::<Vec<_>>()
            .join(",");
        let mut private: *mut pg_sys::List = std::ptr::null_mut();
        private = pg_sys::lappend(private, pg_sys::makeString(pstr(&head)).cast());
        private = pg_sys::lappend(private, pg_sys::makeString(pstr(&csv)).cast());
        for c in &conds {
            private = pg_sys::lappend(private, pg_sys::makeString(pstr(&c.serialize())).cast());
        }
        // fdw_exprs: run-time values. The planner swaps outer-row columns in
        // them for executor parameters after this returns.
        let mut exprs: *mut pg_sys::List = std::ptr::null_mut();
        for e in d.params {
            exprs = pg_sys::lappend(exprs, e.cast());
        }

        pg_sys::make_foreignscan(
            tlist,
            clauses,
            relid,
            exprs,
            private,
            std::ptr::null_mut(),
            std::ptr::null_mut(),
            outer_plan,
        )
    }
}

struct PlanPrivate {
    head: String,
    attnums: Vec<usize>,
    conds: Vec<Cond>,
}

unsafe fn plan_private(plan: *mut pg_sys::Plan) -> PlanPrivate {
    let fs = plan as *mut pg_sys::ForeignScan;
    let items: Vec<String> = list_ptrs((*fs).fdw_private)
        .into_iter()
        .map(|p| cstr((*(p as *mut pg_sys::String)).sval))
        .collect();
    PlanPrivate {
        head: items[0].clone(),
        attnums: items[1].split(',').filter_map(|s| s.parse().ok()).collect(),
        conds: items[2..]
            .iter()
            .filter_map(|s| Cond::deserialize(s))
            .collect(),
    }
}

// =============================================================================
// Execution
// =============================================================================

/// How one selected column is turned from osquery's string into a Datum.
struct ColConv {
    index: usize, // 0-based attribute index in the tuple
    name: String,
    is_text: bool,
    finfo: pg_sys::FmgrInfo,
    ioparam: pg_sys::Oid,
    typmod: i32,
}

struct ScanState {
    head: String,
    conds: Vec<Cond>,
    params: Vec<*mut pg_sys::ExprState>,
    socket: String,
    timeout: Duration,
    cols: Vec<ColConv>,
    natts: usize,
    rows: Option<Vec<OsqRow>>,
    next: usize,
    escontext: pg_sys::ErrorSaveContext,
}

impl ScanState {
    /// The osquery SQL for this scan, with run-time values filled in.
    /// None when a value is NULL: every pushed operator is strict, so the
    /// scan returns no rows and osquery need not be asked.
    unsafe fn render(&self, econtext: *mut pg_sys::ExprContext) -> Option<String> {
        let mut parts = Vec::with_capacity(self.conds.len());
        for c in &self.conds {
            match c {
                Cond::Fixed { sql, .. } => parts.push(sql.clone()),
                Cond::Param {
                    col,
                    op,
                    fam,
                    typoid,
                    expr,
                } => {
                    let es = self.params[*expr];
                    let mut isnull = false;
                    let v = (*es).evalfunc.unwrap()(es, econtext, &mut isnull);
                    if isnull {
                        return None;
                    }
                    // A value osquery can't take literally (NaN, a LIKE
                    // pattern with \) is simply not pushed; the local
                    // filter still applies it.
                    match literal(v, *typoid, *fam) {
                        Some(lit) if op != "LIKE" || like_ok(&lit) => {
                            parts.push(format!("{} {} {}", quote_ident(col), op, lit))
                        }
                        _ => {}
                    }
                }
            }
        }
        let mut sql = self.head.clone();
        if !parts.is_empty() {
            sql.push_str(" WHERE ");
            sql.push_str(&parts.join(" AND "));
        }
        Some(sql)
    }
}

#[pg_guard]
extern "C-unwind" fn begin_foreign_scan(node: *mut pg_sys::ForeignScanState, eflags: c_int) {
    unsafe {
        if eflags & pg_sys::EXEC_FLAG_EXPLAIN_ONLY as c_int != 0 {
            return;
        }
        let plan = (*node).ss.ps.plan;
        let pp = plan_private(plan);
        let rel = (*node).ss.ss_currentRelation;
        let rel_oid = (*rel).rd_id;
        let tupdesc = (*rel).rd_att;

        let ft = pg_sys::GetForeignTable(rel_oid);
        let server = pg_sys::GetForeignServer((*ft).serverid);
        let (socket, timeout) = server_settings(&options_map((*server).options));

        let mut cols = Vec::with_capacity(pp.attnums.len());
        for n in pp.attnums {
            let a = pg_sys::TupleDescAttr(tupdesc, (n - 1) as c_int);
            let mut infunc = pg_sys::Oid::INVALID;
            let mut ioparam = pg_sys::Oid::INVALID;
            pg_sys::getTypeInputInfo((*a).atttypid, &mut infunc, &mut ioparam);
            let mut finfo: pg_sys::FmgrInfo = std::mem::zeroed();
            pg_sys::fmgr_info(infunc, &mut finfo);
            cols.push(ColConv {
                index: n - 1,
                name: cstr((*a).attname.data.as_ptr()),
                is_text: family((*a).atttypid) == Family::Text,
                finfo,
                ioparam,
                typmod: (*a).atttypmod,
            });
        }

        let exprs = (*(plan as *mut pg_sys::ForeignScan)).fdw_exprs;
        let params = list_ptrs(pg_sys::ExecInitExprList(
            exprs,
            node as *mut pg_sys::PlanState,
        ))
        .into_iter()
        .map(|p| p as *mut pg_sys::ExprState)
        .collect();

        let state = ScanState {
            head: pp.head,
            conds: pp.conds,
            params,
            socket,
            timeout,
            cols,
            natts: (*tupdesc).natts as usize,
            rows: None,
            next: 0,
            escontext: pg_sys::ErrorSaveContext {
                type_: pg_sys::NodeTag::T_ErrorSaveContext,
                error_occurred: false,
                details_wanted: false,
                error_data: std::ptr::null_mut(),
            },
        };
        // Owned by the executor's query context: freed (and dropped) with
        // it, even when the query ends in an ERROR.
        let p = PgMemoryContexts::CurrentMemoryContext.leak_and_drop_on_delete(state);
        (*node).fdw_state = p as *mut c_void;
    }
}

#[pg_guard]
extern "C-unwind" fn iterate_foreign_scan(
    node: *mut pg_sys::ForeignScanState,
) -> *mut pg_sys::TupleTableSlot {
    unsafe {
        let st = &mut *((*node).fdw_state as *mut ScanState);
        let slot = (*node).ss.ss_ScanTupleSlot;
        pg_sys::ExecClearTuple(slot);

        if st.rows.is_none() {
            st.rows = Some(match st.render((*node).ss.ps.ps_ExprContext) {
                Some(sql) => run_osquery(&st.socket, st.timeout, &sql),
                None => Vec::new(),
            });
            st.next = 0;
        }
        let rows = st.rows.as_ref().unwrap();
        if st.next >= rows.len() {
            return slot; // empty slot = end of scan
        }
        let row = &rows[st.next];
        st.next += 1;

        let values = (*slot).tts_values;
        let isnull = (*slot).tts_isnull;
        for i in 0..st.natts {
            *values.add(i) = pg_sys::Datum::from(0usize);
            *isnull.add(i) = true;
        }
        let esc = &mut st.escontext as *mut pg_sys::ErrorSaveContext as *mut pg_sys::Node;
        for c in st.cols.iter_mut() {
            let Some(v) = row.get(&c.name) else { continue };
            // osquery reports "no value" as an empty string; that is NULL
            // for every type except text.
            if v.is_empty() && !c.is_text {
                continue;
            }
            let s = CString::new(v.replace('\0', "")).unwrap();
            let mut d = pg_sys::Datum::from(0usize);
            st.escontext.error_occurred = false;
            // Soft errors: a value the column type can't take (a "1.5" in
            // a bigint, say) becomes NULL instead of failing the query.
            if pg_sys::InputFunctionCallSafe(
                &mut c.finfo,
                s.as_ptr() as *mut c_char,
                c.ioparam,
                c.typmod,
                esc,
                &mut d,
            ) {
                *values.add(c.index) = d;
                *isnull.add(c.index) = false;
            }
        }
        pg_sys::ExecStoreVirtualTuple(slot);
        slot
    }
}

#[pg_guard]
extern "C-unwind" fn rescan_foreign_scan(node: *mut pg_sys::ForeignScanState) {
    unsafe {
        let st = (*node).fdw_state as *mut ScanState;
        if st.is_null() {
            return;
        }
        if (*st).params.is_empty() {
            // Same SQL: replay the rows already fetched, a consistent
            // snapshot for the whole query.
            (*st).next = 0;
        } else {
            // New outer row or parameter value: ask osquery again.
            (*st).rows = None;
        }
    }
}

#[pg_guard]
extern "C-unwind" fn end_foreign_scan(node: *mut pg_sys::ForeignScanState) {
    unsafe {
        let st = (*node).fdw_state as *mut ScanState;
        if !st.is_null() {
            (*st).rows = None; // free the rows now; the rest goes with the context
        }
    }
}

#[pg_guard]
extern "C-unwind" fn explain_foreign_scan(
    node: *mut pg_sys::ForeignScanState,
    es: *mut pg_sys::ExplainState,
) {
    unsafe {
        let pp = plan_private((*node).ss.ps.plan);
        let mut sql = pp.head;
        if !pp.conds.is_empty() {
            let parts: Vec<String> = pp.conds.iter().map(Cond::explain).collect();
            sql.push_str(" WHERE ");
            sql.push_str(&parts.join(" AND "));
        }
        pg_sys::ExplainPropertyText(c"osquery SQL".as_ptr(), pstr(&sql), es);
    }
}

// =============================================================================
// IMPORT FOREIGN SCHEMA
// =============================================================================

/// osquery column type -> PostgreSQL type. INTEGER is mapped to bigint
/// because osquery puts 32-bit unsigned values (flags, masks) in INTEGER
/// columns, which would overflow PostgreSQL's signed integer.
fn pg_type(osq: &str) -> &'static str {
    match osq.to_ascii_uppercase().as_str() {
        "INTEGER" | "BIGINT" => "bigint",
        "UNSIGNED BIGINT" | "UNSIGNED_BIGINT" => "numeric",
        "DOUBLE" => "double precision",
        _ => "text", // TEXT, BLOB
    }
}

#[pg_guard]
extern "C-unwind" fn import_foreign_schema(
    stmt: *mut pg_sys::ImportForeignSchemaStmt,
    server_oid: pg_sys::Oid,
) -> *mut pg_sys::List {
    unsafe {
        let server = pg_sys::GetForeignServer(server_oid);
        let server_name = cstr((*server).servername);
        let (socket, timeout) = server_settings(&options_map((*server).options));
        let local_schema = cstr((*stmt).local_schema);
        // OPTIONS (hidden 'false') leaves out HIDDEN columns. They are
        // imported by default: osquery returns them only when named, which
        // is how a foreign scan asks for columns anyway.
        let import_opts = options_map((*stmt).options);
        let with_hidden = import_opts
            .get("hidden")
            .map(|v| v != "false")
            .unwrap_or(true);

        let listed: Vec<String> = list_ptrs((*stmt).table_list)
            .into_iter()
            .map(|p| cstr((*(p as *mut pg_sys::RangeVar)).relname))
            .collect();
        let wanted = |t: &str| match (*stmt).list_type {
            pg_sys::ImportForeignSchemaType::FDW_IMPORT_SCHEMA_LIMIT_TO => {
                listed.iter().any(|l| l == t)
            }
            pg_sys::ImportForeignSchemaType::FDW_IMPORT_SCHEMA_EXCEPT => {
                !listed.iter().any(|l| l == t)
            }
            _ => true,
        };

        let mut client = OsqueryClient::connect(&socket, timeout).unwrap_or_else(|e| error!("{e}"));
        let tables = client
            .query(
                "SELECT name FROM osquery_registry \
                 WHERE registry = 'table' AND active = 1 ORDER BY name",
            )
            .unwrap_or_else(|e| error!("{e}"));

        let mut cmds: *mut pg_sys::List = std::ptr::null_mut();
        for t in tables.iter().filter_map(|r| r.get("name")) {
            if !wanted(t) {
                continue;
            }
            let cols = client
                .table_columns(t)
                .unwrap_or_else(|e| error!("{t}: {e}"));
            let mut defs = Vec::new();
            let mut required = Vec::new();
            for c in &cols {
                let (Some(name), Some(ty)) = (c.get("name"), c.get("type")) else {
                    continue;
                };
                let opts: i64 = c.get("op").and_then(|o| o.parse().ok()).unwrap_or(0);
                if opts & OPT_REQUIRED != 0 {
                    required.push(name.clone());
                }
                if opts & OPT_HIDDEN != 0 && !with_hidden {
                    continue;
                }
                defs.push(format!("{} {}", quote_ident(name), pg_type(ty)));
            }
            if defs.is_empty() {
                continue;
            }
            let mut options = vec![format!("table {}", quote_lit(t))];
            if !required.is_empty() {
                options.push(format!("required {}", quote_lit(&required.join(","))));
            }
            let cmd = format!(
                "CREATE FOREIGN TABLE {}.{} ({}) SERVER {} OPTIONS ({})",
                quote_ident(&local_schema),
                quote_ident(t),
                defs.join(", "),
                quote_ident(&server_name),
                options.join(", ")
            );
            cmds = pg_sys::lappend(cmds, pstr(&cmd).cast());
        }
        cmds
    }
}
