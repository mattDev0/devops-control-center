# --- Build Stage ---
FROM maven:3.10.0-eclipse-temurin-27@sha256:a83dca2f65c72ace081f55a63231adbd6d88741caa4fdc68f7d5c9e450d1070c AS builder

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
FROM eclipse-temurin:26.0.2.1_1-jre-jammy@sha256:788e9c50c5946c0701c12d9e87a6c1399060b35f6d7bb574b529a0c5fb19002a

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
