// =============================================================================
// osquery_fdw: query osquery tables from PostgreSQL
// =============================================================================
//   CREATE EXTENSION osquery_fdw;
//   CREATE SERVER osquery FOREIGN DATA WRAPPER osquery_fdw
//     OPTIONS (socket '/var/osquery/osquery.em', timeout '30');
//   CREATE SCHEMA osquery;
//   IMPORT FOREIGN SCHEMA osquery FROM SERVER osquery INTO osquery;
//   SELECT pid, name FROM osquery.processes WHERE name = 'postgres';
//
// plus osquery_query(sql, server) for statements a foreign table can't
// express (a hash lookup per row of another osquery table, say).
//
// Server options: socket (default /var/osquery/osquery.em),
//                 timeout in seconds (default 30)
// Table options:  table (osquery table name; default: the foreign table
//                 name), required (comma-separated REQUIRED columns; set by
//                 IMPORT FOREIGN SCHEMA, steers the planner to joins that
//                 supply them)
// Import options: hidden 'false' leaves out osquery's HIDDEN columns
// =============================================================================

use std::ffi::CString;

use pgrx::pg_sys;
use pgrx::prelude::*;

mod client;
mod deparse;
mod fdw;

::pgrx::pg_module_magic!();

// -----------------------------------------------------------------------------
// Handler: returns the FdwRoutine. Written as a raw V1 C function because
// its SQL return type, fdw_handler, has no Rust equivalent in pgrx.
// -----------------------------------------------------------------------------
#[no_mangle]
pub extern "C" fn pg_finfo_osquery_fdw_handler() -> &'static pg_sys::Pg_finfo_record {
    const V1: pg_sys::Pg_finfo_record = pg_sys::Pg_finfo_record { api_version: 1 };
    &V1
}

#[no_mangle]
#[pg_guard]
pub unsafe extern "C-unwind" fn osquery_fdw_handler(
    _fcinfo: pg_sys::FunctionCallInfo,
) -> pg_sys::Datum {
    fdw::fdw_routine()
}

// -----------------------------------------------------------------------------
// Validator: rejects unknown options at CREATE/ALTER time, not at query time.
// -----------------------------------------------------------------------------
#[pg_extern]
fn osquery_fdw_validator(options: Vec<Option<String>>, catalog: Option<pg_sys::Oid>) {
    use pg_sys::BuiltinOid as B;
    let catalog = catalog.unwrap_or(pg_sys::Oid::INVALID);
    let allowed: &[&str] = if catalog == B::ForeignServerRelationId.value() {
        &["socket", "timeout"]
    } else if catalog == B::ForeignTableRelationId.value() {
        &["table", "required"]
    } else {
        &[]
    };
    for opt in options.into_iter().flatten() {
        let (key, value) = opt.split_once('=').unwrap_or((opt.as_str(), ""));
        if !allowed.contains(&key) {
            let hint = if allowed.is_empty() {
                "no options are valid here".to_string()
            } else {
                format!("valid options here: {}", allowed.join(", "))
            };
            error!("osquery_fdw: invalid option \"{key}\" ({hint})");
        }
        if key == "timeout" && !matches!(value.parse::<u64>(), Ok(n) if n > 0) {
            error!("osquery_fdw: timeout must be a positive number of seconds");
        }
        if key == "socket" && !value.starts_with('/') {
            error!("osquery_fdw: socket must be an absolute path");
        }
    }
}

// -----------------------------------------------------------------------------
// osquery_query(sql, server): run any osquery SQL, one jsonb object per row.
// -----------------------------------------------------------------------------
// Every value is a JSON string, exactly as osquery returned it. EXECUTE is
// revoked from PUBLIC below: this runs arbitrary osquery SQL, including
// tables (curl, carves) that foreign-table grants would otherwise gate.
// -----------------------------------------------------------------------------
#[pg_extern]
fn osquery_query(
    sql: &str,
    server: default!(&str, "'osquery'"),
) -> SetOfIterator<'static, pgrx::JsonB> {
    let (socket, timeout) = unsafe {
        let name = CString::new(server).unwrap();
        let srv = pg_sys::GetForeignServerByName(name.as_ptr(), false);
        fdw::server_settings(&fdw::options_map((*srv).options))
    };
    let rows = fdw::run_osquery(&socket, timeout, sql);
    SetOfIterator::new(rows.into_iter().map(|r| {
        let obj: serde_json::Map<String, serde_json::Value> = r
            .into_iter()
            .map(|(k, v)| (k, serde_json::Value::String(v)))
            .collect();
        pgrx::JsonB(serde_json::Value::Object(obj))
    }))
}

extension_sql!(
    r#"
CREATE FUNCTION osquery_fdw_handler() RETURNS fdw_handler
  AS 'MODULE_PATHNAME', 'osquery_fdw_handler' LANGUAGE C STRICT;

CREATE FOREIGN DATA WRAPPER osquery_fdw
  HANDLER osquery_fdw_handler
  VALIDATOR osquery_fdw_validator;

REVOKE ALL ON FUNCTION osquery_query(text, text) FROM PUBLIC;
"#,
    name = "osquery_fdw_objects",
    requires = [osquery_fdw_validator, osquery_query],
);
