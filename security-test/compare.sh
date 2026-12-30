#!/usr/bin/env bash
# Usage: security-test/compare.sh IMAGE [LABEL]
# Starts a secured OpenSearch node from IMAGE on the main lab's network (start the main lab first),
# then sends direct queries for access cases (alice, bob, carol) and error cases (no data,
# invalid PromQL, unreachable Prometheus) and prints a Markdown table of HTTP status and response.
# Used to compare the stock image with a build of opensearch-project/sql#6027 (see sql#6062).
set -uo pipefail
IMG=$1; LABEL=${2:-$1}; ADMIN='admin:Lab_Test_Pass_123!'; UP='Lab_User_Pass_456!'; OS=https://localhost:9202
docker rm -f os-cmp >/dev/null 2>&1
docker run -d --name os-cmp --network prom-lab_default -p 9202:9200 \
  -e discovery.type=single-node -e OPENSEARCH_JAVA_OPTS='-Xms768m -Xmx768m' \
  -e 'OPENSEARCH_INITIAL_ADMIN_PASSWORD=Lab_Test_Pass_123!' \
  -e plugins.query.datasources.encryption.masterkey=0123456789abcdefABCDEFgh "$IMG" >/dev/null
until curl -sk -u "$ADMIN" "$OS/_cluster/health" | grep -q '"status"'; do sleep 5; done
api() { curl -sk -u "$ADMIN" -H 'Content-Type: application/json' "$@"; }
sql_ver=$(api "$OS/_cat/plugins?h=component,version" | awk '$1=="opensearch-sql"{print $2}')
mk() { api -X POST "$OS/_plugins/_query/_datasources" -d "{\"name\":\"$1\",\"connector\":\"prometheus\",\"allowedRoles\":[\"promreaders\"],\"properties\":{\"prometheus.uri\":\"$2\"}}" >/dev/null; }
mk lab_prometheus http://prometheus:9090; mk dead_prom http://prometheus:9999
PERMS='{"cluster_permissions":["cluster:admin/opensearch/ql/datasources/read","cluster:admin/opensearch/direct_query/*"]}'
for u in alice bob carol; do api -X PUT "$OS/_plugins/_security/api/internalusers/$u" -d "{\"password\":\"$UP\"}" >/dev/null; done
api -X PUT "$OS/_plugins/_security/api/roles/promreaders" -d "$PERMS" >/dev/null
api -X PUT "$OS/_plugins/_security/api/roles/otherrole" -d "$PERMS" >/dev/null
api -X PUT "$OS/_plugins/_security/api/rolesmapping/promreaders" -d '{"users":["alice"]}' >/dev/null
api -X PUT "$OS/_plugins/_security/api/rolesmapping/otherrole" -d '{"users":["bob"]}' >/dev/null
sleep 3
q() { printf '{"query":"%s","language":"promql","options":{"queryType":"instant","time":"%s"}}' "$1" "$(date +%s)"; }
run() { # case user ds promql
  local body code; body=$(curl -sk -u "$2:$UP" -H 'Content-Type: application/json' -w '\n%{http_code}' -X POST "$OS/_plugins/_directquery/_query/$3" -d "$(q "$4")")
  code=${body##*$'\n'}; body=${body%$'\n'*}
  printf '| %s | %s | `%s` |\n' "$1" "$code" "$(python3 -c 'import json,sys
b=sys.argv[1]
try:
  d=json.loads(b)
  if "results" in d:
    r=list(d["results"].values())[0]; print("results: "+(("%d series" % len(r["result"])) if r.get("result") is not None else json.dumps(r)))
  else:
    e=d.get("error",d); print(json.dumps(e)[:230])
except Exception: print(b[:230])' "$body")"
}
echo "### $LABEL (opensearch-sql $sql_ver)"; echo; echo '| Case | HTTP | Response |'; echo '| :--- | :--- | :--- |'
run 'alice, in promreaders' alice lab_prometheus 'sum(rate(shop_orders_total[1m]))'
run 'alice, valid query with no matching series' alice lab_prometheus 'up{job=\"does-not-exist\"}'
run 'bob, direct query permissions, not in promreaders' bob lab_prometheus 'sum(rate(shop_orders_total[1m]))'
run 'carol, no permissions' carol lab_prometheus 'sum(rate(shop_orders_total[1m]))'
run 'alice, invalid PromQL' alice lab_prometheus 'sum(rate(shop_orders_total[1m])'
run 'alice, Prometheus unreachable' alice dead_prom 'up'
echo; echo "bob log line: $(docker logs os-cmp 2>&1 | grep -o 'User is not authorized to access datasource[^]\"]*' | head -1)"
docker rm -f os-cmp >/dev/null
