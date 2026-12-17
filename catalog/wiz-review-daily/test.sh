#!/bin/sh
set -eu
here=$(cd "$(dirname "$0")" && pwd)
. "$here/../test-params.sh"
work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT
export HOME="$work/home with spaces"
mkdir "$HOME"
cd "$work"
export PATH="$work:$PATH"
cat > date <<'EOF'
#!/bin/sh
printf "%s\n" "${NOW:-2025-01-06T00:00:00Z}"
EOF
chmod +x date
loop="$here/../wiz-review-daily.md"
[ -f "$loop" ] || { echo 'FAIL missing wiz-review-daily catalog entry'; exit 1; }
render_check "$loop" check.sh
chmod +x check.sh
wake() {
  ./check.sh >out
  [ "$(wc -l <out)" -eq 1 ]
  grep -q "^wiz-review-daily since $1 UTC; record: mkdir " out
}
wake first
sh -c "$(sed 's/^.*record: //' out)"
./check.sh >out
[ ! -s out ]
NOW=2025-01-06T23:59:59Z ./check.sh >out
[ ! -s out ]
echo 'ok catches: duplicate daily wake after success'

root="$HOME/.wizloops/wiz-review-daily"
set -- "$root"/*/*
marker=$1
parent=${marker%/*}
mv "$marker" "$parent/2025-01-05T23:59:59Z"
wake 2025-01-05T23:59:59Z
wake 2025-01-05T23:59:59Z
echo 'ok catches: lost retry or wrong cutoff on an overdue run'

echo keep >"$parent/broken"
code=0
./check.sh >out 2>err || code=$?
[ "$code" -eq 2 ] && [ ! -s out ] && [ -s err ] || exit 1
[ "$(cat "$parent/broken")" = keep ]
rm "$parent/broken"
wake 2025-01-05T23:59:59Z
sh -c "$(sed 's/^.*record: //' out)"
[ -d "$parent/2025-01-05T23:59:59Z" ]
echo 'ok catches: partial marker reads advancing the cutoff'

render_check "$loop" check.sh '{"repo":"-x/$(touch injected)"}'
wake first
[ ! -e injected ]
echo 'ok catches: parameter execution or shared repository state'
