FROM eclipse-temurin:24.0.2_12-jre-alpine

ARG JVM_ARGS=""
RUN apk --no-cache add curl

WORKDIR /app

COPY ./build/libs/connector-cp.jar /app

EXPOSE 8080 8181 8282 9191

HEALTHCHECK --interval=5s --timeout=5s --retries=10 CMD curl --fail http://localhost:8080/api/check/health

ENV ENV_JVM_ARGS=$JVM_ARGS
ENTRYPOINT [ "sh", "-c", "exec java $ENV_JVM_ARGS -jar connector-cp.jar"]
