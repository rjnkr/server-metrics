#!/bin/sh
# Creates (or updates) two shared Seq dashboards: "Server metrics" (host CPU, load, memory and disk, one line per
# Host) and "Container metrics" (CPU, memory and disk per container). Needs only curl and jq and a Seq API key with
# the Setup permission in a file, so it can run on the Seq host itself. The key is read from the file, never printed:
#   ssh beheerder@10.10.10.1 'SEQ_ADMIN_URL=http://localhost:8180 SEQ_ADMIN_KEY_FILE=~/.seq-dashboard-key sh -s' < seq-dashboards.sh
# DRY_RUN=1 only prints the dashboards; leave it out to create them. Re-running updates them instead of duplicating.

: "${SEQ_ADMIN_URL:=http://seq}"
: "${SERVER_TITLE:=Server metrics}"
: "${CONTAINER_TITLE:=Container metrics}"
: "${DRY_RUN:=}"

# The key can also come from a file, so it never appears on a command line
[ -z "$SEQ_ADMIN_KEY" ] && [ -n "$SEQ_ADMIN_KEY_FILE" ] && SEQ_ADMIN_KEY=$(tr -d ' \r\n' < "$SEQ_ADMIN_KEY_FILE")
[ -n "$SEQ_ADMIN_KEY" ] || { echo "Set SEQ_ADMIN_KEY or SEQ_ADMIN_KEY_FILE" >&2; exit 1; }

seq() { curl -sf -m 15 -H "X-Seq-ApiKey: $SEQ_ADMIN_KEY" -H "Content-Type: application/json" "$@"; }

me=$(seq "$SEQ_ADMIN_URL/api/users/current") || { echo "Seq API on $SEQ_ADMIN_URL refused the key" >&2; exit 1; }
me=$(echo "$me" | jq -r '.Id')
# A key without a user can only see shared dashboards
query="shared=true"; [ "$me" != "null" ] && query="ownerId=$me&shared=true"
dashboards=$(seq "$SEQ_ADMIN_URL/api/dashboards/?$query") || { echo "Listing dashboards failed (does the key have Setup permission?)" >&2; exit 1; }

# chart <title> <width> <type> <where> <group by, comma-separated> <measurement=label>...
# Line and bar charts are bucketed over time by Seq itself, so GroupBy only splits the series. Labels become
# column names in the query, so they must be plain identifiers (no spaces, % or keywords such as "in").
chart() {
    title=$1 width=$2 type=$3 where=$4 groupby=$5; shift 5
    for m; do printf '%s\n' "$m"; done | jq -R -s -c --arg title "$title" --argjson width "$width" --arg type "$type" \
        --arg where "$where" --arg groupby "$groupby" '
        { Title: $title,
          Queries: [{ DataSource: "Stream",
                      Measurements: (split("\n") | map(select(. != "") | capture("^(?<Value>.*)=(?<Label>[^=]+)$"))),
                      Where: $where, GroupBy: ($groupby | split(",") | map(select(. != ""))),
                      DisplayStyle: { Type: $type, LineFillToZeroY: ($type == "Line"), LineShowMarkers: false,
                                      SuppressLegend: false, Palette: "Default" } }],
          DisplayStyle: { WidthColumns: $width, HeightRows: 1 } }'
}

host="Application = 'server-metrics'"
server=$(
    chart "CPU %"                    3 Value "$host" "" "mean(CpuPercent)=CpuPercent"
    chart "Memory %"                 3 Value "$host" "" "mean(MemUsedPercent)=MemUsedPercent"
    chart "Disk %"                   3 Value "$host" "" "max(DiskUsedPercent)=DiskUsedPercent"
    chart "Disk free (GB)"           3 Value "$host" "" "min(DiskFreeGB)=DiskFreeGB"
    chart "CPU %"                    6 Line  "$host" "Host" "mean(CpuPercent)=avg" "max(CpuPercent)=max"
    chart "Load average"             6 Line  "$host" "Host" "mean(Load1)=Load1" "mean(Load5)=Load5" "mean(Load15)=Load15"
    chart "Cores in use / available" 6 Line  "$host" "Host" "mean(CpuUsedCores)=InUse" "max(CpuCores)=Cores"
    chart "Memory (GB)"              6 Line  "$host" "Host" "mean(MemUsedMB) / 1024=used" "max(MemTotalMB) / 1024=total"
    chart "Memory %"                 6 Line  "$host" "Host" "mean(MemUsedPercent)=used"
    chart "Disk (GB)"                6 Line  "$host" "Host" "max(DiskUsedGB)=used" "min(DiskFreeGB)=free"
)

ctr="Application = 'container-metrics'"
containers=$(
    chart "Containers"                     3 Value "$ctr" ""          "count(distinct(Container))=containers"
    chart "CPU % (all containers)"         3 Value "$ctr" ""          "mean(CpuPercent) * count(distinct(Container))=CpuPercent"
    chart "Memory (MB, all containers)"    3 Value "$ctr" ""          "sum(MemUsedMB) / count(distinct(@Timestamp))=MemUsedMB"
    chart "Warnings"                       3 Value "$ctr and @Level = 'Warning'" "" "count(*)=warnings"
    chart "CPU % per container"            6 Line  "$ctr" "Container" "mean(CpuPercent)=CpuPercent"
    chart "Memory (MB) per container"      6 Line  "$ctr" "Container" "mean(MemUsedMB)=MemUsedMB"
    chart "Memory % of limit"              6 Line  "$ctr" "Container" "mean(MemUsedPercent)=MemUsedPercent"
    chart "Disk, writable layer (MB)"      6 Line  "$ctr" "Container" "max(DiskUsedMB)=DiskUsedMB"
    chart "Per container (average over range)" 12 Table "$ctr" "Container" \
        "mean(CpuPercent)=CpuPercent" "max(CpuPercent)=CpuPercentMax" "mean(MemUsedMB)=MemUsedMB" "max(MemUsedMB)=MemUsedMBMax" \
        "max(DiskUsedMB)=DiskUsedMB"
)

for title in "$SERVER_TITLE" "$CONTAINER_TITLE"; do
    charts=$server; [ "$title" = "$CONTAINER_TITLE" ] && charts=$containers
    dashboard=$(echo "$charts" | jq -s -c --arg title "$title" \
        '{ Title: $title, OwnerId: null, IsProtected: false, SignalExpression: null, Charts: . }')
    existing=$(echo "$dashboards" | jq -r --arg t "$title" 'map(select(.Title == $t)) | first | .Id // empty')

    if [ -n "$DRY_RUN" ]; then
        echo "$title ($([ -n "$existing" ] && echo update || echo create)):"
        echo "$dashboard" | jq -r '.Charts[] | "  \(.Title): \([.Queries[].Measurements[].Value] | join(", "))"'
    elif [ -n "$existing" ]; then
        echo "$dashboard" | jq --arg id "$existing" '.Id = $id' | seq -o /dev/null -X PUT "$SEQ_ADMIN_URL/api/dashboards/$existing" --data-binary @- \
            && echo "updated: $title" || echo "updating $title failed" >&2
    else
        echo "$dashboard" | seq -o /dev/null -X POST "$SEQ_ADMIN_URL/api/dashboards/" --data-binary @- \
            && echo "created: $title" || echo "creating $title failed" >&2
    fi
done
