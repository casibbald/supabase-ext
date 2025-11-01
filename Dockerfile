# Custom PostgreSQL image: Supabase base + pg_duckdb extension
# Multi-stage build: compile extensions in postgres:18 (matches what's actually installed), then add to Supabase image

# Stage 1: Build pg_duckdb extension
# Note: postgres:17 image actually contains PostgreSQL 18, so we'll build for 18
FROM postgres:17 AS builder

# Install build dependencies
RUN apt-get update && apt-get install -y \
    build-essential \
    git \
    cmake \
    ninja-build \
    python3 \
    postgresql-server-dev-all \
    postgresql-contrib \
    pkg-config \
    wget \
    unzip \
    ca-certificates \
    liblz4-dev \
    libicu-dev \
    libcurl4-openssl-dev \
    && rm -rf /var/lib/apt/lists/*

# Set build directory
WORKDIR /tmp

# Install DuckDB library (amd64)
RUN echo "Installing DuckDB library for linux-amd64" && \
    wget --no-check-certificate -q https://github.com/duckdb/duckdb/releases/download/v1.4.1/libduckdb-linux-amd64.zip -O /tmp/duckdb.zip && \
    unzip -q /tmp/duckdb.zip -d /tmp/duckdb && \
    mkdir -p /usr/local/lib && \
    cp /tmp/duckdb/libduckdb.so /usr/local/lib/libduckdb.so && \
    chmod 755 /usr/local/lib/libduckdb.so && \
    rm -rf /tmp/duckdb /tmp/duckdb.zip && \
    ldconfig || true

# Build and install pg_duckdb extension
RUN git clone --depth 1 --recursive https://github.com/duckdb/pg_duckdb.git /tmp/pg_duckdb && \
    cd /tmp/pg_duckdb && \
    export LD_LIBRARY_PATH=/usr/local/lib:$LD_LIBRARY_PATH && \
    export DUCKDB_LIBRARY_PATH=/usr/local/lib/libduckdb.so && \
    # Use PostgreSQL 17 pg_config explicitly (postgres:17 image has both 17 and 18)
    PG_CONFIG=/usr/lib/postgresql/17/bin/pg_config && \
    if [ ! -f "$PG_CONFIG" ]; then \
        PG_CONFIG=$(which pg_config || find /usr -name pg_config 2>/dev/null | head -1); \
    fi && \
    echo "Using PG_CONFIG: $PG_CONFIG" && \
    $PG_CONFIG --version && \
    PG_VERSION=$($PG_CONFIG --version | grep -oE '[0-9]+' | head -1) && \
    echo "PostgreSQL version detected: $PG_VERSION" && \
    $PG_CONFIG --includedir && \
    # Skip building DuckDB submodule - use pre-built library
    # Set DUCKDB_LIBRARY_PATH so pg_duckdb uses the pre-built library
    export DUCKDB_LIBRARY_PATH=/usr/local/lib/libduckdb.so && \
    # Add ICU include path to CXXFLAGS in Makefile
    sed -i '/^PG_CXXFLAGS/s|$| -I/usr/include/unicode|' Makefile.global || \
    echo "PG_CXXFLAGS += -I/usr/include/unicode" >> Makefile.global || true && \
    # Also ensure ICU library is linked
    sed -i '/^SHLIB_LINK/s|$| -licuuc -licudata|' Makefile.global || \
    echo "SHLIB_LINK += -licuuc -licudata" >> Makefile.global || true && \
    # Allow DuckDB to build from source (it's needed)
    # Remove the skip-build approach - let it build DuckDB
    make PG_CONFIG=$PG_CONFIG && \
    make PG_CONFIG=$PG_CONFIG install && \
    # Find where extension was installed
    find /usr/share/postgresql /usr/lib/postgresql -name "*pg_duckdb*" 2>/dev/null | head -10 && \
    cd / && \
    rm -rf /tmp/pg_duckdb

# Stage 2: Supabase PostgreSQL image + pg_duckdb
# Using PostgreSQL 17 Supabase image (latest available as of build)
# Note: Use generic tag that works across architectures, or specify platform
FROM supabase/postgres:17.6.1.035

# Copy DuckDB library from builder
COPY --from=builder /usr/local/lib/libduckdb.so /usr/local/lib/libduckdb.so
RUN ldconfig || true

# Copy pg_duckdb extension files from builder
# Find and copy from wherever they were installed
RUN mkdir -p /tmp/extensions && \
    find /usr/share/postgresql -name "*pg_duckdb*" -exec cp -v {} /tmp/extensions/ \; 2>/dev/null || true && \
    find /usr/lib/postgresql -name "*pg_duckdb*" -exec cp -v {} /tmp/extensions/ \; 2>/dev/null || true && \
    ls -la /tmp/extensions/ || (echo "ERROR: No pg_duckdb files found!" && exit 1)

# Copy to Supabase PostgreSQL 17 paths
COPY --from=builder /tmp/extensions/pg_duckdb.control /usr/share/postgresql/17/extension/
COPY --from=builder /tmp/extensions/pg_duckdb*.sql /usr/share/postgresql/17/extension/
COPY --from=builder /tmp/extensions/pg_duckdb.so /usr/lib/postgresql/17/lib/

# Create extension installation script
# Supabase already has many extensions (uuid-ossp, pgcrypto, file_fdw, postgres_fdw, etc.)
# We just need to add pg_duckdb
RUN echo '#!/bin/bash\n\
set -e\n\
psql -v ON_ERROR_STOP=1 --username "$POSTGRES_USER" --dbname "$POSTGRES_DB" <<-EOSQL\n\
    -- Enable pg_duckdb extension (custom compiled)\n\
    CREATE EXTENSION IF NOT EXISTS pg_duckdb;\n\
    \n\
    -- Configure pg_duckdb settings\n\
    ALTER DATABASE "$POSTGRES_DB" SET duckdb.enable_optimizer = on;\n\
EOSQL\n\
' > /docker-entrypoint-initdb.d/01-pg-duckdb.sh && \
    chmod +x /docker-entrypoint-initdb.d/01-pg-duckdb.sh

# Configure PostgreSQL to load pg_duckdb at startup
# Supabase uses PostgreSQL 17
RUN echo "shared_preload_libraries = 'pg_duckdb'" >> /usr/share/postgresql/17/postgresql.conf.sample && \
    echo "duckdb.enable_optimizer = on" >> /usr/share/postgresql/17/postgresql.conf.sample

# Set library path for runtime
ENV LD_LIBRARY_PATH=/usr/local/lib:${LD_LIBRARY_PATH}

# Metadata
LABEL maintainer="PriceWhisperer"
LABEL description="Supabase PostgreSQL 17 with pg_duckdb extension"
LABEL extensions="pg_duckdb + all Supabase extensions"
LABEL base_image="supabase/postgres:17.6.1.035_amd64"
