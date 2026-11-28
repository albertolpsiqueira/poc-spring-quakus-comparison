FROM quay.io/quarkus/ubi9-quarkus-micro-image:2.0
WORKDIR /work/
COPY target/*-runner /work/application
RUN chmod 775 /work/application
EXPOSE 8084
ENTRYPOINT ["./application", "-Xms512m", "-Xmx512m", "-Dquarkus.http.host=0.0.0.0"]