FROM eclipse-temurin:24.0.2_12-jre-alpine

ARG JVM_ARGS=""
RUN apk --no-cache add curl

WORKDIR /app

COPY ./build/libs/connector-dp.jar /app

EXPOSE 8083 9291 8383

HEALTHCHECK --interval=5s --timeout=5s --retries=10 CMD curl --fail http://localhost:8083/api/check/health

ENV ENV_JVM_ARGS=$JVM_ARGS
ENTRYPOINT [ "sh", "-c", "exec java $ENV_JVM_ARGS -jar connector-dp.jar"]
