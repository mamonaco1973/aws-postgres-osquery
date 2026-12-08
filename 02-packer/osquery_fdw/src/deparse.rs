// =============================================================================
// deparse.rs: PostgreSQL WHERE conditions -> osquery (SQLite) conditions
// =============================================================================
// Only conditions with the same meaning on both sides are translated:
//
//   text columns     col = x, col LIKE 'pattern', col IN (...)
//   numeric columns  col = <> < > <= >= x, col IN (...)
//
// where x is a constant, or any expression that doesn't read this table and
// isn't volatile: a $1 parameter, or the outer row's column in a nested
// loop join. Those are evaluated at scan time (Cond::Param) and spliced in
// as literals.
//
// Text ranges, ILIKE, IS NULL, OR, functions of a column and casts to other
// types stay in PostgreSQL. Every condition, pushed or not, is still
// rechecked by PostgreSQL on each returned row, so osquery only ever has to
// return a superset (SQLite's LIKE ignoring case is fine for that).
// =============================================================================

use std::ffi::{c_char, c_int};

use pgrx::is_a;
use pgrx::pg_sys;

use crate::fdw::{cstr, list_ptrs, quote_ident, quote_lit};

/// Type families a condition can be pushed for.
#[derive(PartialEq, Clone, Copy, Debug)]
pub enum Family {
    Text,
    Number,
    Other,
}

impl Family {
    fn code(self) -> char {
        match self {
            Family::Text => 't',
            Family::Number => 'n',
            Family::Other => 'o',
        }
    }
    fn from_code(c: &str) -> Family {
        match c {
            "t" => Family::Text,
            "n" => Family::Number,
            _ => Family::Other,
        }
    }
}

pub fn family(typoid: pg_sys::Oid) -> Family {
    use pg_sys::BuiltinOid as B;
    match B::from_u32(typoid.to_u32()) {
        Ok(B::TEXTOID) | Ok(B::VARCHAROID) => Family::Text,
        Ok(B::INT2OID) | Ok(B::INT4OID) | Ok(B::INT8OID) | Ok(B::FLOAT4OID) | Ok(B::FLOAT8OID)
        | Ok(B::NUMERICOID) => Family::Number,
        _ => Family::Other,
    }
}

/// One condition for osquery's WHERE clause.
#[derive(Debug, Clone)]
pub enum Cond {
    /// Fully rendered at plan time: `"col" = 'x'`.
    Fixed {
        col: String,
        op: String,
        sql: String,
    },
    /// `"col" <op> <value of fdw_exprs[expr]>`, rendered per scan.
    Param {
        col: String,
        op: String,
        fam: Family,
        typoid: pg_sys::Oid,
        expr: usize,
    },
}

impl Cond {
    pub fn col(&self) -> &str {
        match self {
            Cond::Fixed { col, .. } | Cond::Param { col, .. } => col,
        }
    }
    pub fn op(&self) -> &str {
        match self {
            Cond::Fixed { op, .. } | Cond::Param { op, .. } => op,
        }
    }

    /// Does this condition count as a constraint for a REQUIRED column?
    /// osquery accepts equality, IN and LIKE.
    pub fn satisfies_required(&self) -> bool {
        matches!(self.op(), "=" | "IN" | "LIKE")
    }

    /// Text form stored in the plan's fdw_private (plans are copied, so it
    /// must survive as plain String nodes).
    pub fn serialize(&self) -> String {
        match self {
            Cond::Fixed { col, op, sql } => format!("F\t{col}\t{op}\t{sql}"),
            Cond::Param {
                col,
                op,
                fam,
                typoid,
                expr,
            } => {
                format!(
                    "P\t{col}\t{op}\t{}\t{}\t{expr}",
                    fam.code(),
                    typoid.to_u32()
                )
            }
        }
    }

    pub fn deserialize(s: &str) -> Option<Cond> {
        let f: Vec<&str> = s.splitn(6, '\t').collect();
        match *f.first()? {
            "F" if f.len() >= 4 => Some(Cond::Fixed {
                col: f[1].into(),
                op: f[2].into(),
                // The SQL itself may contain tabs; it is everything after
                // the third separator.
                sql: s.splitn(4, '\t').nth(3)?.into(),
            }),
            "P" if f.len() == 6 => Some(Cond::Param {
                col: f[1].into(),
                op: f[2].into(),
                fam: Family::from_code(f[3]),
                typoid: pg_sys::Oid::from(f[4].parse::<u32>().ok()?),
                expr: f[5].parse().ok()?,
            }),
            _ => None,
        }
    }

    /// For EXPLAIN: parameters shown as $1, $2 ... (1-based expr index).
    pub fn explain(&self) -> String {
        match self {
            Cond::Fixed { sql, .. } => sql.clone(),
            Cond::Param { col, op, expr, .. } => {
                format!("{} {} ${}", quote_ident(col), op, expr + 1)
            }
        }
    }
}

pub unsafe fn strip_relabel(mut n: *mut pg_sys::Node) -> *mut pg_sys::Node {
    while !n.is_null() && is_a(n, pg_sys::NodeTag::T_RelabelType) {
        n = (*(n as *mut pg_sys::RelabelType)).arg as *mut pg_sys::Node;
    }
    n
}

/// Column name and family when `n` is a plain column of the scanned table.
unsafe fn column_of(
    n: *mut pg_sys::Node,
    relid: pg_sys::Index,
    rel_oid: pg_sys::Oid,
) -> Option<(String, Family)> {
    let n = strip_relabel(n);
    if n.is_null() || !is_a(n, pg_sys::NodeTag::T_Var) {
        return None;
    }
    let v = n as *mut pg_sys::Var;
    if (*v).varno as pg_sys::Index != relid || (*v).varattno < 1 || (*v).varlevelsup != 0 {
        return None;
    }
    let name = cstr(pg_sys::get_attname(rel_oid, (*v).varattno, false));
    Some((name, family((*v).vartype)))
}

/// Render one datum as an osquery literal for a column of family `fam`.
pub unsafe fn literal(value: pg_sys::Datum, typoid: pg_sys::Oid, fam: Family) -> Option<String> {
    if family(typoid) != fam {
        return None;
    }
    let mut out = pg_sys::Oid::INVALID;
    let mut varlena = false;
    pg_sys::getTypeOutputInfo(typoid, &mut out, &mut varlena);
    let s = cstr(pg_sys::OidOutputFunctionCall(out, value));
    match fam {
        Family::Text => Some(quote_lit(&s)),
        // Only finite numbers: SQLite has no NaN or Infinity literal.
        Family::Number => match s.parse::<f64>() {
            Ok(f) if f.is_finite() => Some(s),
            _ => None,
        },
        Family::Other => None,
    }
}

/// PostgreSQL's LIKE escape is backslash; SQLite's LIKE has none by
/// default, so such a pattern would match different rows there.
pub fn like_ok(lit: &str) -> bool {
    !lit.contains('\\')
}

/// Context shared by all conditions of one scan.
pub struct Deparser {
    pub root: *mut pg_sys::PlannerInfo,
    pub relid: pg_sys::Index,
    pub rel_oid: pg_sys::Oid,
    /// Expressions evaluated at scan time; become the plan's fdw_exprs.
    pub params: Vec<*mut pg_sys::Node>,
}

impl Deparser {
    /// The value side of a condition: a constant, or a run-time value.
    unsafe fn value(
        &mut self,
        n: *mut pg_sys::Node,
        col: String,
        op: String,
        fam: Family,
    ) -> Option<Cond> {
        let n = strip_relabel(n);
        if n.is_null() {
            return None;
        }
        if is_a(n, pg_sys::NodeTag::T_Const) {
            let c = n as *mut pg_sys::Const;
            if (*c).constisnull {
                return None;
            }
            let lit = literal((*c).constvalue, (*c).consttype, fam)?;
            if op == "LIKE" && !like_ok(&lit) {
                return None;
            }
            let sql = format!("{} {} {}", quote_ident(&col), op, lit);
            return Some(Cond::Fixed { col, op, sql });
        }
        // Anything else must not read this table and must give the same
        // answer for the whole scan.
        let varnos = pg_sys::pull_varnos(self.root, n);
        if pg_sys::bms_is_member(self.relid as c_int, varnos)
            || pg_sys::contain_volatile_functions(n)
        {
            return None;
        }
        let typoid = pg_sys::exprType(n);
        if family(typoid) != fam {
            return None;
        }
        self.params.push(n);
        Some(Cond::Param {
            col,
            op,
            fam,
            typoid,
            expr: self.params.len() - 1,
        })
    }

    /// col <op> value, or value <op> col.
    unsafe fn op_expr(&mut self, e: *mut pg_sys::OpExpr) -> Option<Cond> {
        let args = list_ptrs((*e).args);
        if args.len() != 2 {
            return None;
        }
        let mut op = cstr(pg_sys::get_opname((*e).opno));
        let (l, r) = (args[0] as *mut pg_sys::Node, args[1] as *mut pg_sys::Node);
        let ((col, fam), other) = if let Some(c) = column_of(l, self.relid, self.rel_oid) {
            (c, r)
        } else {
            let c = column_of(r, self.relid, self.rel_oid)?;
            // value <op> col: mirror the operator.
            op = match op.as_str() {
                "<" => ">".into(),
                ">" => "<".into(),
                "<=" => ">=".into(),
                ">=" => "<=".into(),
                "=" | "<>" => op,
                _ => return None,
            };
            (c, l)
        };

        let ok = match fam {
            // No text ranges: SQLite compares bytes, PostgreSQL uses the
            // collation, so osquery could drop rows PostgreSQL would keep.
            Family::Text => matches!(op.as_str(), "=" | "~~"),
            Family::Number => matches!(op.as_str(), "=" | "<>" | "<" | ">" | "<=" | ">="),
            Family::Other => false,
        };
        if !ok {
            return None;
        }
        if op == "~~" {
            op = "LIKE".into();
        }
        self.value(other, col, op, fam)
    }

    /// col IN (constants) / col = ANY('{...}'). Only constant arrays.
    unsafe fn in_expr(&mut self, e: *mut pg_sys::ScalarArrayOpExpr) -> Option<Cond> {
        if !(*e).useOr || cstr(pg_sys::get_opname((*e).opno)) != "=" {
            return None;
        }
        let args = list_ptrs((*e).args);
        if args.len() != 2 {
            return None;
        }
        let (col, fam) = column_of(args[0] as *mut pg_sys::Node, self.relid, self.rel_oid)?;
        let n = strip_relabel(args[1] as *mut pg_sys::Node);
        if !is_a(n, pg_sys::NodeTag::T_Const) || (*(n as *mut pg_sys::Const)).constisnull {
            return None;
        }
        let c = n as *mut pg_sys::Const;
        let arr =
            pg_sys::pg_detoast_datum((*c).constvalue.cast_mut_ptr()) as *mut pg_sys::ArrayType;
        let elemtype = (*arr).elemtype;
        let (mut len, mut byval, mut align) = (0i16, false, 0 as c_char);
        pg_sys::get_typlenbyvalalign(elemtype, &mut len, &mut byval, &mut align);
        let mut elems: *mut pg_sys::Datum = std::ptr::null_mut();
        let mut nulls: *mut bool = std::ptr::null_mut();
        let mut count: c_int = 0;
        pg_sys::deconstruct_array(
            arr,
            elemtype,
            len as c_int,
            byval,
            align,
            &mut elems,
            &mut nulls,
            &mut count,
        );
        if count == 0 {
            return None;
        }
        let mut lits = Vec::with_capacity(count as usize);
        for i in 0..count as usize {
            if *nulls.add(i) {
                return None;
            }
            lits.push(literal(*elems.add(i), elemtype, fam)?);
        }
        let sql = format!("{} IN ({})", quote_ident(&col), lits.join(", "));
        Some(Cond::Fixed {
            col,
            op: "IN".into(),
            sql,
        })
    }

    pub unsafe fn clause(&mut self, n: *mut pg_sys::Node) -> Option<Cond> {
        if is_a(n, pg_sys::NodeTag::T_OpExpr) {
            self.op_expr(n as *mut pg_sys::OpExpr)
        } else if is_a(n, pg_sys::NodeTag::T_ScalarArrayOpExpr) {
            self.in_expr(n as *mut pg_sys::ScalarArrayOpExpr)
        } else {
            None
        }
    }
}
