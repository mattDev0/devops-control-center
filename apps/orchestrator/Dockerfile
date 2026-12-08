# --- Build Stage ---
FROM maven:3.10.0-eclipse-temurin-25@sha256:84bd96155bf37d1be2858433aee89320f487c2d21faf06406640e7dc2b82d686 AS builder

WORKDIR /app

# Download dependencies alone first, so this layer stays cached until pom.xml
# changes.
COPY pom.xml .
RUN mvn -B dependency:go-offline

# Build the application
COPY src ./src
RUN mvn -B package -DskipTests && \
    cp target/orchestrator-0.0.1-SNAPSHOT.jar /app/app.jar

# --- Final Stage ---
FROM eclipse-temurin:25.0.4.1_1-jre-jammy@sha256:7d1b8bf8b361b932f8c76589b963bc164e4fff416d832169f8dfe26c8aae8f50

WORKDIR /app

# Install curl for container health checks; upgrade picks up Ubuntu security fixes
# that land before a new base image is published
ARG OS_PATCH_DATE=default
# hadolint ignore=DL3008
RUN : "${OS_PATCH_DATE}" && apt-get update && apt-get upgrade -y && apt-get install -y --no-install-recommends curl && rm -rf /var/lib/apt/lists/*

# Create a non-root user and group with numeric UID/GID
RUN groupadd -g 10001 -r appuser && useradd -u 10001 -r -g appuser appuser

# Copy the built jar from the builder and assign ownership to appuser
COPY --from=builder --chown=appuser:appuser /app/app.jar app.jar

# Switch to the non-root user (using numeric ID for Kubernetes runAsNonRoot verification)
USER 10001

# Expose the orchestrator port
EXPOSE 8080

# Run the application
ENTRYPOINT ["java", "-jar", "app.jar"]
