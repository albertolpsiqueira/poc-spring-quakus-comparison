#!/bin/bash
# Benchmark (H2 em memoria) dos 4 apps na mesma sessao:
# Spring Boot, Spring no Quarkus, Quarkus JVM e Quarkus nativo.
# Resultado em results-all/summary.csv
#
# Uso:
#   ROUNDS=1 ./run-all-4.sh                          # todos os apps, 1 rodada
#   ROUNDS=3 ./run-all-4.sh                          # medicao completa
#   ONLY="quarkus-native-crud" ROUNDS=1 ./run-all-4.sh   # somente os apps listados

APPS=("spring-boot-crud:8081" "quarkus-spring-crud:8082" "quarkus-crud:8083" "quarkus-native-crud:8084")
TESTS=("read" "write" "list")
ROUNDS=${ROUNDS:-3}
ONLY=${ONLY:-}
HOST=127.0.0.1
OUTDIR=results-all

ALL_CONTAINERS="spring-boot-crud quarkus-spring-crud quarkus-crud quarkus-native-crud"
trap 'docker rm -f $ALL_CONTAINERS >/dev/null 2>&1' EXIT

mkdir -p $OUTDIR
echo "app,round,test,startup_ms,mem_start,mem_end,req_per_s,avg_ms,p95_ms,p99_ms,fail_rate" > $OUTDIR/summary.csv

docker rm -f $ALL_CONTAINERS >/dev/null 2>&1

for round in $(seq 1 $ROUNDS); do
  for entry in "${APPS[@]}"; do
    APP=${entry%%:*}
    PORT=${entry##*:}

    if [ -n "$ONLY" ] && [[ " $ONLY " != *" $APP "* ]]; then
      continue
    fi

    for TEST in "${TESTS[@]}"; do
      echo ">>> rodada $round | $APP | $TEST"
      docker rm -f $APP >/dev/null 2>&1

      # startup: do docker run ate a primeira resposta 200
      # (JAVA_TOOL_OPTIONS e ignorado pelo executavel nativo, que ja leva -Xms/-Xmx no ENTRYPOINT)
      start=$(date +%s%N)
      docker run -d --name $APP --cpus=2 --memory=1g -p $PORT:$PORT \
        -e JAVA_TOOL_OPTIONS="-Xms512m -Xmx512m" $APP >/dev/null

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
      k6 run -e BASE_URL=http://$HOST:$PORT -e TEST=$TEST \
        --summary-trend-stats="avg,med,p(90),p(95),p(99),max" \
        --summary-export=$OUT perf.js > $OUTDIR/${APP}-${TEST}-r${round}.log 2>&1

      mem_end=$(docker stats --no-stream --format "{{.MemUsage}}" $APP | awk '{print $1}')

      rps=$(jq -r '.metrics["http_reqs{phase:measure}"].rate // "n/a"' $OUT)
      avg=$(jq -r '.metrics["http_req_duration{phase:measure}"].avg // "n/a"' $OUT)
      p95=$(jq -r '.metrics["http_req_duration{phase:measure}"]["p(95)"] // "n/a"' $OUT)
      p99=$(jq -r '.metrics["http_req_duration{phase:measure}"]["p(99)"] // "n/a"' $OUT)
      fail=$(jq -r '.metrics["http_req_failed{phase:measure}"].value // "n/a"' $OUT)

      echo "$APP,$round,$TEST,$startup,$mem_start,$mem_end,$rps,$avg,$p95,$p99,$fail" >> $OUTDIR/summary.csv

      docker rm -f $APP >/dev/null 2>&1
      sleep 10   # deixa a maquina esfriar antes do proximo
    done
  done
done

echo "Pronto: $OUTDIR/summary.csv"
