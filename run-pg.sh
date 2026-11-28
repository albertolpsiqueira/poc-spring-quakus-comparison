#!/bin/bash
# Benchmark com PostgreSQL em container, 4 apps na mesma sessao:
#   spring-boot-crud, quarkus-spring-crud, quarkus-crud (JVM) e quarkus-native-crud (nativo).
# Resultado em results-pg/summary.csv
#
# Uso:
#   QUICK=1 ./run-pg.sh                        # teste curto (~15 min): warm-up 10s, medicao 20s, 1 rodada
#   ROUNDS=3 ./run-pg.sh                       # medicao completa (60s + 120s, ~2h30)
#   ONLY="quarkus-native-crud" QUICK=1 ./run-pg.sh   # somente os apps listados

APPS=("spring-boot-crud:8081" "quarkus-spring-crud:8082" "quarkus-crud:8083" "quarkus-native-crud:8084")
TESTS=("read" "write" "list")
ONLY=${ONLY:-}
QUICK=${QUICK:-0}
HOST=127.0.0.1

if [ "$QUICK" = "1" ]; then
  WARMUP_S=${WARMUP_S:-10}; MEASURE_S=${MEASURE_S:-20}; ROUNDS=${ROUNDS:-1}; SETTLE=${SETTLE:-3}
else
  WARMUP_S=${WARMUP_S:-60}; MEASURE_S=${MEASURE_S:-120}; ROUNDS=${ROUNDS:-3}; SETTLE=${SETTLE:-10}
fi

NET=poc-net
DB=poc-postgres
DB_IMAGE=postgres:17
DB_USER=poc
DB_PASSWORD=poc
DB_NAME=pocdb
OUTDIR=results-pg
[ "$QUICK" = "1" ] && OUTDIR=results-pg-quick

ALL_CONTAINERS="$DB spring-boot-crud quarkus-spring-crud quarkus-crud quarkus-native-crud"
trap 'docker rm -f $ALL_CONTAINERS >/dev/null 2>&1' EXIT

selected() { [ -z "$ONLY" ] || [[ " $ONLY " == *" $1 "* ]]; }

# ---------- pre-checagens ----------
for entry in "${APPS[@]}"; do
  APP=${entry%%:*}; PORT=${entry##*:}
  selected $APP || continue
  docker image inspect $APP >/dev/null 2>&1 || { echo "ERRO: imagem '$APP' nao encontrada (docker images | grep crud)"; exit 1; }
  if ss -ltn 2>/dev/null | grep -q ":$PORT "; then echo "ERRO: porta $PORT ja esta em uso"; exit 1; fi
done
docker pull -q $DB_IMAGE >/dev/null || { echo "ERRO: nao consegui baixar $DB_IMAGE"; exit 1; }
docker network inspect $NET >/dev/null 2>&1 || docker network create $NET >/dev/null
docker rm -f $ALL_CONTAINERS >/dev/null 2>&1

mkdir -p $OUTDIR
echo "app,round,test,startup_ms,mem_start,mem_end,db_mem_end,app_cpu_pct,db_cpu_pct,req_per_s,avg_ms,p95_ms,p99_ms,fail_rate" > $OUTDIR/summary.csv

# ---------- registro do ambiente ----------
{
  echo "data: $(date -Iseconds)"
  echo "modo: $([ "$QUICK" = "1" ] && echo quick || echo completo) warmup=${WARMUP_S}s medicao=${MEASURE_S}s rodadas=${ROUNDS}"
  echo "nproc: $(nproc)"
  free -h | head -2
  docker --version
  for img in spring-boot-crud quarkus-spring-crud quarkus-crud; do
    if docker image inspect $img >/dev/null 2>&1; then
      echo "--- java ($img)"
      docker run --rm --entrypoint java $img -version 2>&1
    fi
  done
  echo "--- postgres"
  docker run --rm --entrypoint postgres $DB_IMAGE --version 2>&1
} > $OUTDIR/env.txt 2>&1

start_db() {
  docker rm -f $DB >/dev/null 2>&1
  docker run -d --name $DB --network $NET --cpus=2 --memory=1g \
    -e POSTGRES_USER=$DB_USER -e POSTGRES_PASSWORD=$DB_PASSWORD -e POSTGRES_DB=$DB_NAME \
    $DB_IMAGE >/dev/null

  # -h 127.0.0.1 forca TCP: durante a inicializacao o Postgres so escuta no socket
  local tries=0
  until docker exec $DB pg_isready -h 127.0.0.1 -U $DB_USER -d $DB_NAME >/dev/null 2>&1; do
    sleep 0.5
    tries=$((tries+1))
    if [ $tries -gt 120 ]; then
      echo "ERRO: postgres nao subiu em 60s"
      docker logs $DB | tail -20
      exit 1
    fi
  done
}

# Amostra a CPU (% de um nucleo; maximo 200% com --cpus=2) dentro da fase de medicao.
sample_cpu() {
  local app=$1 outfile=$2
  sleep $((WARMUP_S + 20))
  local n=$((MEASURE_S / 12))
  [ $n -lt 1 ] && n=1
  for i in $(seq 1 $n); do
    docker stats --no-stream --format "{{.Name}} {{.CPUPerc}}" $app $DB >> "$outfile"
    sleep 3
  done
}

for round in $(seq 1 $ROUNDS); do
  for entry in "${APPS[@]}"; do
    APP=${entry%%:*}
    PORT=${entry##*:}
    selected $APP || continue

    for TEST in "${TESTS[@]}"; do
      echo ">>> rodada $round | $APP | $TEST"

      docker rm -f $APP >/dev/null 2>&1
      start_db

      # startup do app: do docker run ate a primeira resposta 200
      # (JAVA_TOOL_OPTIONS e ignorado pelo executavel nativo, que ja leva -Xms/-Xmx no ENTRYPOINT)
      start=$(date +%s%N)
      docker run -d --name $APP --network $NET --cpus=2 --memory=1g -p $PORT:$PORT \
        -e JAVA_TOOL_OPTIONS="-Xms512m -Xmx512m" \
        -e DB_URL="jdbc:postgresql://$DB:5432/$DB_NAME" \
        -e DB_USER=$DB_USER -e DB_PASSWORD=$DB_PASSWORD \
        $APP >/dev/null

      tries=0
      until curl -sf -o /dev/null http://$HOST:$PORT/users; do
        sleep 0.05
        tries=$((tries+1))
        if [ $((tries % 20)) -eq 0 ] && [ "$(docker inspect -f '{{.State.Running}}' $APP 2>/dev/null)" != "true" ]; then
          echo "ERRO: $APP encerrou durante o startup"
          docker logs $APP | tail -30
          exit 1
        fi
        if [ $tries -gt 1200 ]; then
          echo "ERRO: $APP nao subiu em 60s"
          docker logs $APP | tail -30
          exit 1
        fi
      done
      end=$(date +%s%N)
      startup=$(( (end-start)/1000000 ))

      mem_start=$(docker stats --no-stream --format "{{.MemUsage}}" $APP | awk '{print $1}')

      OUT=$OUTDIR/${APP}-${TEST}-r${round}.json
      CPUFILE=$OUTDIR/${APP}-${TEST}-r${round}.cpu
      : > $CPUFILE

      sample_cpu $APP $CPUFILE &
      SAMPLER=$!

      k6 run -e BASE_URL=http://$HOST:$PORT -e TEST=$TEST \
        -e WARMUP_S=$WARMUP_S -e MEASURE_S=$MEASURE_S \
        --summary-trend-stats="avg,med,p(90),p(95),p(99),max" \
        --summary-export=$OUT perf.js > $OUTDIR/${APP}-${TEST}-r${round}.log 2>&1
      K6_EXIT=$?

      wait $SAMPLER

      if [ $K6_EXIT -ne 0 ] && [ $K6_EXIT -ne 99 ]; then
        echo "ERRO: k6 falhou (codigo $K6_EXIT). Veja $OUTDIR/${APP}-${TEST}-r${round}.log"
        tail -15 $OUTDIR/${APP}-${TEST}-r${round}.log
        exit 1
      fi

      mem_end=$(docker stats --no-stream --format "{{.MemUsage}}" $APP | awk '{print $1}')
      db_mem_end=$(docker stats --no-stream --format "{{.MemUsage}}" $DB | awk '{print $1}')

      app_cpu=$(awk -v n="$APP" '$1==n {v=$2; gsub("%","",v); s+=v; c++} END {if (c) printf "%.1f", s/c; else print "n/a"}' $CPUFILE)
      db_cpu=$(awk -v n="$DB" '$1==n {v=$2; gsub("%","",v); s+=v; c++} END {if (c) printf "%.1f", s/c; else print "n/a"}' $CPUFILE)

      rps=$(jq -r '.metrics["http_reqs{phase:measure}"].rate // "n/a"' $OUT)
      avg=$(jq -r '.metrics["http_req_duration{phase:measure}"].avg // "n/a"' $OUT)
      p95=$(jq -r '.metrics["http_req_duration{phase:measure}"]["p(95)"] // "n/a"' $OUT)
      p99=$(jq -r '.metrics["http_req_duration{phase:measure}"]["p(99)"] // "n/a"' $OUT)
      fail=$(jq -r '.metrics["http_req_failed{phase:measure}"].value // "n/a"' $OUT)

      echo "$APP,$round,$TEST,$startup,$mem_start,$mem_end,$db_mem_end,$app_cpu,$db_cpu,$rps,$avg,$p95,$p99,$fail" >> $OUTDIR/summary.csv

      docker rm -f $APP $DB >/dev/null 2>&1
      sleep $SETTLE   # deixa a maquina esfriar antes do proximo
    done
  done
done

echo "Pronto: $OUTDIR/summary.csv"
