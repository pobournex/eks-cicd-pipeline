#!/bin/bash
set -euxo pipefail

apt-get update
apt-get install -y docker.io docker-compose-v2 openssl
systemctl enable --now docker

# SonarQube needs these kernel settings
echo "vm.max_map_count=262144" > /etc/sysctl.d/99-sonarqube.conf
echo "fs.file-max=65536" >> /etc/sysctl.d/99-sonarqube.conf
sysctl --system

mkdir -p /opt/sonarqube
cd /opt/sonarqube

# Database password is generated on the server, never stored in Git
echo "POSTGRES_PASSWORD=$(openssl rand -hex 16)" > .env
chmod 600 .env

cat > docker-compose.yml <<'EOF'
services:
  db:
    image: postgres:16
    restart: unless-stopped
    environment:
      POSTGRES_USER: sonar
      POSTGRES_PASSWORD: ${POSTGRES_PASSWORD}
      POSTGRES_DB: sonar
    volumes:
      - pgdata:/var/lib/postgresql/data
  sonarqube:
    image: sonarqube:community
    restart: unless-stopped
    depends_on:
      - db
    ports:
      - "9000:9000"
    environment:
      SONAR_JDBC_URL: jdbc:postgresql://db:5432/sonar
      SONAR_JDBC_USERNAME: sonar
      SONAR_JDBC_PASSWORD: ${POSTGRES_PASSWORD}
    volumes:
      - sq_data:/opt/sonarqube/data
      - sq_extensions:/opt/sonarqube/extensions
      - sq_logs:/opt/sonarqube/logs
volumes:
  pgdata:
  sq_data:
  sq_extensions:
  sq_logs:
EOF

docker compose up -d