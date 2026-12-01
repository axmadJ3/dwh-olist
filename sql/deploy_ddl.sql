\set ON_ERROR_STOP on
\ir 00_init/01_schemas.sql
\ir 00_init/02_extensions.sql
\ir 00_init/03_servers.sql
\ir 00_init/04_audit_ddl.sql
\ir 00_init/05_etl_functions.sql
\ir 01_raw/ddl/01_foreign_tables.sql
\ir 01_raw/ddl/02_raw_tables.sql
\ir 02_staging/ddl/01_staging_tables.sql
\ir 02_staging/ddl/02_reject_rules.sql
\ir 03_ods/ddl/01_staging_tables.sql
\ir 04_dds/ddl/01_dds_tables.sql