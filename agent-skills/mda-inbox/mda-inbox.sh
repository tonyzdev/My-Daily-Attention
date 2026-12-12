#!/bin/zsh
# Read-only view of My Daily Attention's inbox (what was pasted on the Mac or sent from the phone).
#   mda-inbox.sh recent [N]      newest N entries (default 15)
#   mda-inbox.sh search WORDS    entries whose text, url, title or summary contain WORDS (all of them)
#   mda-inbox.sh show ID         one entry in full (text, url, image path, the AI tidy: line, title, summary, next step)
DB="${MDA_DB:-$HOME/Library/Application Support/MyDailyAttention/attention.sqlite}"
[[ -f "$DB" ]] || { echo "MDA database not found: $DB" >&2; exit 1; }
q() { sqlite3 -readonly -separator $'\t' "file:$DB?mode=ro" "$@"; }
esc() { print -r -- "${1//\'/''}"; }

# Newest tidy per entry, with the line's name.
read -r -d '' BASE <<'SQL'
WITH t AS (
  SELECT et.*, ROW_NUMBER() OVER (PARTITION BY et.entry_id ORDER BY d.created_at DESC) AS rn
  FROM entry_tidies et JOIN derivations d ON d.id = et.derivation_id
)
SELECT e.id, strftime('%m-%d %H:%M', e.created_at, 'unixepoch', 'localtime') AS at, e.source, e.kind,
       COALESCE(s.name, t.proposed_sphere_name, '') AS line, COALESCE(t.title, '') AS title,
       replace(replace(substr(COALESCE(e.text, e.url, e.image_path, ''), 1, 120), char(10), ' '), char(9), ' ') AS content
FROM entries e LEFT JOIN t ON t.entry_id = e.id AND t.rn = 1 LEFT JOIN spheres s ON s.id = t.sphere_id
SQL

case "$1" in
  recent|"")
    n=${2:-15}; [[ "$n" == <-> ]] || n=15
    print "id\tat\tsource\tkind\tline\ttitle\tcontent"
    q "$BASE ORDER BY e.created_at DESC LIMIT $n;" ;;
  search)
    shift; [[ $# -gt 0 ]] || { echo "usage: search WORDS" >&2; exit 2; }
    where="1=1"
    for w in "$@"; do
      w=$(esc "$w")
      where+=" AND (e.text LIKE '%$w%' OR e.url LIKE '%$w%' OR t.title LIKE '%$w%' OR t.summary LIKE '%$w%' OR s.name LIKE '%$w%')"
    done
    print "id\tat\tsource\tkind\tline\ttitle\tcontent"
    q "$BASE WHERE $where ORDER BY e.created_at DESC LIMIT 30;" ;;
  show)
    id=$(esc "$2"); [[ -n "$id" ]] || { echo "usage: show ID" >&2; exit 2; }
    q -line "WITH t AS (SELECT et.*, ROW_NUMBER() OVER (PARTITION BY et.entry_id ORDER BY d.created_at DESC) rn
             FROM entry_tidies et JOIN derivations d ON d.id = et.derivation_id)
      SELECT e.id, datetime(e.created_at,'unixepoch','localtime') AS at, e.source, e.kind, e.text, e.url, e.image_path,
             COALESCE(s.name, t.proposed_sphere_name) AS line, t.title, t.summary, t.next_step, t.intents, t.answer
      FROM entries e LEFT JOIN t ON t.entry_id = e.id AND t.rn = 1 LEFT JOIN spheres s ON s.id = t.sphere_id
      WHERE e.id = '$id';" ;;
  *) sed -n '2,5p' "$0"; exit 2 ;;
esac
