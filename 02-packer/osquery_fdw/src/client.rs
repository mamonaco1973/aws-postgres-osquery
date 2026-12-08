// =============================================================================
// client.rs: minimal Thrift client for the osqueryd extension socket
// =============================================================================
// osqueryd listens on a Unix socket (--extensions_socket, by default
// /var/osquery/osquery.em) and speaks Thrift's binary protocol over a plain
// buffered transport. The interface is
// osquery/extensions/thrift/osquery.thrift:
//
//   service Extension {
//     ExtensionResponse call(1:string registry, 2:string item,
//                            3:map<string,string> request), ...
//   }
//   service ExtensionManager extends Extension {
//     ExtensionResponse query(1:string sql), ...
//   }
//   struct ExtensionResponse { 1:ExtensionStatus status,
//                              2:list<map<string,string>> response }
//   struct ExtensionStatus   { 1:i32 code, 2:string message, 3:i64 uuid }
//
// Only query() and Extension.call() are needed, so they are written by hand
// on top of the thrift crate's protocol layer instead of generating the
// whole service.
// Strings are read as bytes and decoded lossily: osquery returns whatever the
// kernel or a file gave it (a process cmdline, a file name), and one invalid
// UTF-8 byte must not fail the whole query.
// =============================================================================

use std::cell::Cell;
use std::collections::HashMap;
use std::io::{self, ErrorKind, Read, Write};
use std::os::unix::net::UnixStream;
use std::rc::Rc;
use std::time::{Duration, Instant};

use thrift::protocol::{
    TBinaryInputProtocol, TBinaryOutputProtocol, TFieldIdentifier, TInputProtocol, TMapIdentifier,
    TMessageIdentifier, TMessageType, TOutputProtocol, TStructIdentifier, TType,
};
use thrift::transport::{TBufferedReadTransport, TBufferedWriteTransport};

/// One result row: column name -> value, exactly as osquery returned it.
pub type OsqRow = HashMap<String, String>;

// How often a blocked read or write wakes up to let PostgreSQL process
// interrupts. Without it, Ctrl-C and statement_timeout would wait for the
// whole osquery timeout.
const POLL: Duration = Duration::from_millis(250);

// -----------------------------------------------------------------------------
// PgStream: the socket, made cancellable
// -----------------------------------------------------------------------------
// Each read/write waits at most POLL, runs CHECK_FOR_INTERRUPTS (which
// raises the pending ERROR, as a Rust panic pgrx turns back into an ERROR),
// and gives up once `timeout` passes with no progress.
// -----------------------------------------------------------------------------
struct PgStream {
    s: UnixStream,
    timeout: Duration,
    timed_out: Rc<Cell<bool>>,
}

impl PgStream {
    fn retry<T>(&mut self, mut f: impl FnMut(&mut UnixStream) -> io::Result<T>) -> io::Result<T> {
        let start = Instant::now();
        loop {
            match f(&mut self.s) {
                Err(e)
                    if matches!(
                        e.kind(),
                        ErrorKind::WouldBlock | ErrorKind::TimedOut | ErrorKind::Interrupted
                    ) =>
                {
                    pgrx::check_for_interrupts!();
                    if start.elapsed() >= self.timeout {
                        self.timed_out.set(true);
                        return Err(io::Error::new(ErrorKind::TimedOut, "osquery timeout"));
                    }
                }
                r => return r,
            }
        }
    }
}

impl Read for PgStream {
    fn read(&mut self, buf: &mut [u8]) -> io::Result<usize> {
        self.retry(|s| s.read(buf))
    }
}

impl Write for PgStream {
    fn write(&mut self, buf: &[u8]) -> io::Result<usize> {
        self.retry(|s| s.write(buf))
    }
    fn flush(&mut self) -> io::Result<()> {
        self.s.flush()
    }
}

/// A connection to osqueryd's extension manager.
pub struct OsqueryClient {
    input: TBinaryInputProtocol<TBufferedReadTransport<PgStream>>,
    output: TBinaryOutputProtocol<TBufferedWriteTransport<PgStream>>,
    seq: i32,
    timeout: Duration,
    timed_out: Rc<Cell<bool>>,
}

impl OsqueryClient {
    /// Connect to the socket. `timeout` is how long osquery may go without
    /// sending a byte, so a wedged osqueryd can't hang a backend forever.
    pub fn connect(socket: &str, timeout: Duration) -> Result<Self, String> {
        let s = UnixStream::connect(socket)
            .map_err(|e| format!("cannot connect to osquery socket {socket}: {e}"))?;
        s.set_read_timeout(Some(POLL)).map_err(|e| e.to_string())?;
        s.set_write_timeout(Some(POLL)).map_err(|e| e.to_string())?;
        let timed_out = Rc::new(Cell::new(false));
        let r = PgStream {
            s: s.try_clone().map_err(|e| e.to_string())?,
            timeout,
            timed_out: timed_out.clone(),
        };
        let w = PgStream {
            s,
            timeout,
            timed_out: timed_out.clone(),
        };
        Ok(OsqueryClient {
            input: TBinaryInputProtocol::new(TBufferedReadTransport::new(r), false),
            output: TBinaryOutputProtocol::new(TBufferedWriteTransport::new(w), true),
            seq: 0,
            timeout,
            timed_out,
        })
    }

    /// Run a SQL statement inside osquery and return its rows.
    pub fn query(&mut self, sql: &str) -> Result<Vec<OsqRow>, String> {
        self.call("query", Args::Sql(sql))
    }

    /// A table's column definitions straight from its table plugin:
    /// Extension.call("table", <name>, {action: columns}). Unlike PRAGMA
    /// table_info, each row carries "op", osquery's ColumnOptions bitmask
    /// (INDEX 1, REQUIRED 2, ADDITIONAL 4, OPTIMIZED 8, HIDDEN 16), which is
    /// the only place osquery says which columns a query must constrain.
    pub fn table_columns(&mut self, table: &str) -> Result<Vec<OsqRow>, String> {
        let rows = self.call("call", Args::TableColumns(table))?;
        Ok(rows
            .into_iter()
            .filter(|r| r.get("id").map(String::as_str) == Some("column"))
            .collect())
    }

    fn io_error(&self, method: &str, what: &str, e: thrift::Error) -> String {
        if self.timed_out.get() {
            format!(
                "osquery did not answer within {}s (server option timeout)",
                self.timeout.as_secs()
            )
        } else if matches!(&e, thrift::Error::Transport(t)
            if matches!(t.kind, thrift::TransportErrorKind::EndOfFile
                | thrift::TransportErrorKind::NotOpen))
        {
            // What a relay (systemd-socket-proxyd) does when osqueryd is
            // down: accept, fail to connect onward, close.
            format!("osquery closed the connection during {method} (is osqueryd running?)")
        } else {
            format!("osquery {method}: {what} failed: {e}")
        }
    }

    // -------------------------------------------------------------------------
    // One request/response round trip. Both methods used here return an
    // ExtensionResponse.
    // -------------------------------------------------------------------------
    fn call(&mut self, method: &str, args: Args) -> Result<Vec<OsqRow>, String> {
        self.seq += 1;
        if let Err(e) = self.send(method, args) {
            return Err(self.io_error(method, "send", e));
        }
        let resp = match self.receive(method) {
            Ok(r) => r,
            Err(e) => return Err(self.io_error(method, "receive", e)),
        };
        match resp {
            Reply::Ok { code: 0, rows, .. } => Ok(rows),
            Reply::Ok { code, message, .. } => {
                Err(format!("osquery returned status {code}: {message}"))
            }
            Reply::Exception(msg) => Err(format!("osquery {method}: {msg}")),
        }
    }

    fn send(&mut self, method: &str, args: Args) -> thrift::Result<()> {
        let o = &mut self.output;
        o.write_message_begin(&TMessageIdentifier::new(
            method,
            TMessageType::Call,
            self.seq,
        ))?;
        o.write_struct_begin(&TStructIdentifier::new(format!("{method}_args")))?;
        match args {
            // query(1:string sql)
            Args::Sql(sql) => {
                o.write_field_begin(&TFieldIdentifier::new("sql", TType::String, 1))?;
                o.write_string(sql)?;
                o.write_field_end()?;
            }
            // call(1:string registry, 2:string item, 3:map<string,string>)
            Args::TableColumns(table) => {
                o.write_field_begin(&TFieldIdentifier::new("registry", TType::String, 1))?;
                o.write_string("table")?;
                o.write_field_end()?;
                o.write_field_begin(&TFieldIdentifier::new("item", TType::String, 2))?;
                o.write_string(table)?;
                o.write_field_end()?;
                o.write_field_begin(&TFieldIdentifier::new("request", TType::Map, 3))?;
                o.write_map_begin(&TMapIdentifier::new(TType::String, TType::String, 1))?;
                o.write_string("action")?;
                o.write_string("columns")?;
                o.write_map_end()?;
                o.write_field_end()?;
            }
        }
        o.write_field_stop()?;
        o.write_struct_end()?;
        o.write_message_end()?;
        o.flush()
    }

    fn receive(&mut self, method: &str) -> thrift::Result<Reply> {
        let i = &mut self.input;
        let ident = i.read_message_begin()?;
        if ident.message_type == TMessageType::Exception {
            let err = thrift::Error::read_application_error_from_in_protocol(i)?;
            i.read_message_end()?;
            return Ok(Reply::Exception(err.message));
        }
        if ident.name != method || ident.sequence_number != self.seq {
            return Err(thrift::Error::Application(thrift::ApplicationError::new(
                thrift::ApplicationErrorKind::WrongMethodName,
                format!("unexpected reply {} #{}", ident.name, ident.sequence_number),
            )));
        }

        // <method>_result { 0: ExtensionResponse success }
        let mut reply = Reply::Ok {
            code: -1,
            message: "empty reply".into(),
            rows: Vec::new(),
        };
        i.read_struct_begin()?;
        loop {
            let f = i.read_field_begin()?;
            if f.field_type == TType::Stop {
                break;
            }
            if f.id == Some(0) && f.field_type == TType::Struct {
                reply = read_extension_response(i)?;
            } else {
                i.skip(f.field_type)?;
            }
            i.read_field_end()?;
        }
        i.read_struct_end()?;
        i.read_message_end()?;
        Ok(reply)
    }
}

enum Args<'a> {
    Sql(&'a str),
    TableColumns(&'a str),
}

enum Reply {
    Ok {
        code: i32,
        message: String,
        rows: Vec<OsqRow>,
    },
    Exception(String),
}

fn read_text(i: &mut dyn TInputProtocol) -> thrift::Result<String> {
    let bytes = i.read_bytes()?;
    Ok(match String::from_utf8(bytes) {
        Ok(s) => s,
        Err(e) => String::from_utf8_lossy(e.as_bytes()).into_owned(),
    })
}

fn read_extension_response(i: &mut dyn TInputProtocol) -> thrift::Result<Reply> {
    let mut code = 0;
    let mut message = String::new();
    let mut rows = Vec::new();

    i.read_struct_begin()?;
    loop {
        let f = i.read_field_begin()?;
        if f.field_type == TType::Stop {
            break;
        }
        match (f.id, f.field_type) {
            // 1: ExtensionStatus status
            (Some(1), TType::Struct) => {
                i.read_struct_begin()?;
                loop {
                    let s = i.read_field_begin()?;
                    if s.field_type == TType::Stop {
                        break;
                    }
                    match (s.id, s.field_type) {
                        (Some(1), TType::I32) => code = i.read_i32()?,
                        (Some(2), TType::String) => message = read_text(i)?,
                        _ => i.skip(s.field_type)?,
                    }
                    i.read_field_end()?;
                }
                i.read_struct_end()?;
            }
            // 2: list<map<string,string>> response
            (Some(2), TType::List) => {
                let list = i.read_list_begin()?;
                rows.reserve(list.size.max(0) as usize);
                for _ in 0..list.size {
                    let map = i.read_map_begin()?;
                    let mut row = HashMap::with_capacity(map.size.max(0) as usize);
                    for _ in 0..map.size {
                        let k = read_text(i)?;
                        let v = read_text(i)?;
                        row.insert(k, v);
                    }
                    i.read_map_end()?;
                    rows.push(row);
                }
                i.read_list_end()?;
            }
            _ => i.skip(f.field_type)?,
        }
        i.read_field_end()?;
    }
    i.read_struct_end()?;
    Ok(Reply::Ok {
        code,
        message,
        rows,
    })
}
