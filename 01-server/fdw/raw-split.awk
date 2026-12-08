# ==============================================================================
# FILE: raw-split.awk   (filter: one audit log file on stdin -> rows on stdout)
# ==============================================================================
# Backs audit_fdw.raw_csv: one output row per audit log line, no ausearch.
# Run by the raw wrapper once per file, after zcat -f and utf8-clean, with
#   awk -v src=<file name> -f raw-split.awk
# Written for POSIX awk: Ubuntu's default awk is mawk (no gensub, no
# 3-argument match, no strtonum).
#
# Output columns, separated by 0x02 (PostgreSQL reads them as CSV with
# delimiter E'\x02' and quote E'\x01', so quotes and backslashes in the data
# pass through untouched):
#   1 source file  2 line number  3 record type  4 epoch "SEC.MSS"
#   5 serial       6 fields (JSON object)        7 ENRICHED fields (JSON
#   object, empty = NULL when the line has no 0x1d separator)
#   8 the original line
#
# Parsing happens here, not in SQL: regexes over 100K records take about a
# minute in PostgreSQL. A record line looks like
#   [node=N ]type=T msg=audit(SEC.MSS:SERIAL): k=v k="v" k='v w' ...
#     0x1d K=v K="v" ...                 (log_format = ENRICHED, the default)
# Values are kept EXACTLY as written: quotes stay, hex stays hex. Decoding is
# the job of audit_fdw.raw_events, which reads only the fields it needs.
# Tokens without "=" (e.g. an AVC's "{ read }") are skipped; a repeated key
# keeps its last value (jsonb semantics).
#
# The original line is printed as is, except 0x01, 0x02 and CR, which would
# break the CSV row: they become the text \x01, \x02, \r (counted on
# stderr). auditd hex-encodes such bytes itself, so this should never fire.
# ==============================================================================

BEGIN {
  OFS = "\002"
  for (i = 1; i < 32; i++) ORD[sprintf("%c", i)] = i
  ORD["\177"] = 127
  escaped = 0; unparsed = 0
}

# ------------------------------------------------------------------------------
# jstr S: S as a JSON string literal. Uses split/join instead of gsub,
# because backslashes in gsub replacements differ between awk versions.
# Control characters are looked for only when the line has any (CTL).
# ------------------------------------------------------------------------------
function jstr(s,    n, p, i, out, c) {
  if (index(s, "\\")) {
    n = split(s, p, /\\/); s = p[1]
    for (i = 2; i <= n; i++) s = s "\\\\" p[i]
  }
  if (index(s, "\"")) {
    n = split(s, p, /"/); s = p[1]
    for (i = 2; i <= n; i++) s = s "\\\"" p[i]
  }
  if (CTL && s ~ /[\001-\037\177]/) {
    out = ""
    for (i = 1; i <= length(s); i++) {
      c = substr(s, i, 1)
      out = out ((c in ORD) ? sprintf("\\u%04x", ORD[c]) : c)
    }
    s = out
  }
  return "\"" s "\""
}

# ------------------------------------------------------------------------------
# kv_json S: the k=v pairs of S as a JSON object of strings.
# S is split on single spaces (one split per line: a regex loop over the
# string costs ~60 us a line). A value that starts with " or ' and doesn't
# end with it took spaces with it, so the following pieces are joined back
# until the closing quote: msg='op=login acct="x" ...' stays one value.
# ------------------------------------------------------------------------------
function kv_json(s,    n, t, i, out, sep, e, key, val, c) {
  out = "{"; sep = ""
  n = split(s, t, / /)
  for (i = 1; i <= n; i++) {
    if (!(e = index(t[i], "="))) continue   # empty, or not key=value
    key = substr(t[i], 1, e - 1)
    val = substr(t[i], e + 1)
    c = substr(val, 1, 1)
    if ((c == "\"" || c == "'") &&
        (length(val) == 1 || substr(val, length(val)) != c)) {
      while (i < n) {
        val = val " " t[++i]
        if (substr(t[i], length(t[i])) == c && t[i] != "") break
      }
    }
    # Fast paths (most tokens): nothing to escape, or just "the quotes".
    if (CTL || index(key, "\\") || index(key, "\"") || index(val, "\\"))
      out = out sep jstr(key) ":" jstr(val)
    else if (!index(val, "\""))
      out = out sep "\"" key "\":\"" val "\""
    else if (c == "\"" && !index(substr(val, 2, length(val) - 2), "\""))
      out = out sep "\"" key "\":\"\\\"" \
            substr(val, 2, length(val) - 2) "\\\"\""
    else
      out = out sep "\"" key "\":" jstr(val)
    sep = ","
  }
  return out "}"
}

{
  line = $0
  if (line ~ /[\001\002\r]/) {
    gsub(/\001/, "\\x01", line); gsub(/\002/, "\\x02", line)
    gsub(/\r/, "\\r", line)
    escaped++
  }

  CTL = ($0 ~ /[\001-\034\036\037\177]/)   # any control byte but 0x1d

  # Split off the ENRICHED part (after 0x1d).
  main = $0; enr = ""
  if ((p = index(main, "\035"))) {
    enr = kv_json(substr(main, p + 1))
    main = substr(main, 1, p - 1)
  }

  # Header: [node=N ]type=T msg=audit(SEC.MSS:SERIAL):
  type = ""; epoch = ""; serial = ""; body = main
  if ((p = index(main, " msg=audit(")) &&
      match(main, /type=[^ ]+ msg=audit\(/)) {
    head = substr(main, 1, p - 1)        # "[node=N ]type=T"
    rest = substr(main, p + 11)          # "SEC.MSS:SERIAL): k=v ..."
    sub(/^.*type=/, "", head); type = head
    if (match(rest, /^[0-9]+\.[0-9]+:[0-9]+\)/)) {
      stamp = substr(rest, 1, RLENGTH - 1)
      c = index(stamp, ":")
      epoch = substr(stamp, 1, c - 1); serial = substr(stamp, c + 1)
      body = substr(rest, RLENGTH + 1)
      sub(/^:/, "", body)
      if (match(main, /^node=[^ ]+ /)) body = substr(main, 1, RLENGTH) body
    } else {
      type = ""
    }
  }
  if (type == "") unparsed++

  print src, FNR, type, epoch, serial, kv_json(body), enr, line
}

END {
  if (escaped)
    print "raw-split: " src ": escaped 0x01/0x02/CR in " escaped " lines" \
      > "/dev/stderr"
  if (unparsed)
    print "raw-split: " src ": " unparsed " lines without a record header" \
      > "/dev/stderr"
}
