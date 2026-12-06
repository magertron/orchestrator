{{/*
MCP Orchestrator Helm chart helpers
*/}}

{{- define "mcp.name" -}}
{{- default .Chart.Name .Values.nameOverride | trunc 63 | trimSuffix "-" }}
{{- end }}

{{/*
mcp.fullname — release+chart name, deduplicated when one is a prefix of the other.

  Three cases:
    1. Release name is a prefix of chart name (release="mcp", chart="mcp-orchestrator")
       -> use chart name alone (no "mcp-mcp-orchestrator" doubling)
    2. Release name already contains chart name (release="mcp-orchestrator-prod")
       -> use release name alone
    3. Otherwise concatenate (release="prod", chart="mcp-orchestrator")
       -> "prod-mcp-orchestrator"
*/}}
{{- define "mcp.fullname" -}}
{{- if .Values.fullnameOverride }}
{{- .Values.fullnameOverride | trunc 63 | trimSuffix "-" }}
{{- else }}
{{- $name := default .Chart.Name .Values.nameOverride }}
{{- if hasPrefix .Release.Name $name }}
{{- $name | trunc 63 | trimSuffix "-" }}
{{- else if contains $name .Release.Name }}
{{- .Release.Name | trunc 63 | trimSuffix "-" }}
{{- else }}
{{- printf "%s-%s" .Release.Name $name | trunc 63 | trimSuffix "-" }}
{{- end }}
{{- end }}
{{- end }}

{{- define "mcp.namespace" -}}
{{- default .Release.Namespace }}
{{- end }}

{{- define "mcp.labels" -}}
app.kubernetes.io/name: {{ include "mcp.name" . }}
app.kubernetes.io/instance: {{ .Release.Name }}
app.kubernetes.io/version: {{ .Chart.AppVersion | quote }}
app.kubernetes.io/managed-by: {{ .Release.Service }}
helm.sh/chart: {{ printf "%s-%s" .Chart.Name .Chart.Version | replace "+" "_" | trunc 63 | trimSuffix "-" }}
{{- end }}

{{- define "mcp.selectorLabels" -}}
app: mcp-orchestrator
app.kubernetes.io/name: {{ include "mcp.name" . }}
app.kubernetes.io/instance: {{ .Release.Name }}
{{- end }}

{{- define "mcp.postgresHost" -}}
{{ include "mcp.fullname" . }}-postgres.{{ include "mcp.namespace" . }}.svc.cluster.local
{{- end }}

{{/* ── Postgres TLS (postgresql.tls) ─────────────────────────────────────────
     Secret names. Each leaf Secret has tls.crt, tls.key and ca.crt, the shape
     cert-manager writes, so a customer can point these at their own
     Certificates and set postgresql.tls.generate=false. */}}
{{- define "mcp.pgTls.caSecret" -}}
{{- $s := (.Values.postgresql.tls | default dict).secrets | default dict -}}
{{- $s.ca | default (printf "%s-postgres-ca" (include "mcp.fullname" .)) -}}
{{- end }}
{{- define "mcp.pgTls.platformSecret" -}}
{{- $s := (.Values.postgresql.tls | default dict).secrets | default dict -}}
{{- $s.platform | default (printf "%s-postgres-tls" (include "mcp.fullname" .)) -}}
{{- end }}
{{- define "mcp.pgTls.inventorySecret" -}}
{{- $s := (.Values.postgresql.tls | default dict).secrets | default dict -}}
{{- $s.inventory | default (printf "%s-inventory-postgres-tls" (include "mcp.fullname" .)) -}}
{{- end }}
{{- define "mcp.pgTls.replicationSecret" -}}
{{- $s := (.Values.postgresql.tls | default dict).secrets | default dict -}}
{{- $s.replication | default (printf "%s-postgres-replication-tls" (include "mcp.fullname" .)) -}}
{{- end }}

{{/* Server flags for a chart Postgres with TLS on. Same for both instances. */}}
{{- define "mcp.pgTls.serverArgs" -}}
{{- $tls := .Values.postgresql.tls | default dict -}}
- -c
- ssl=on
- -c
- ssl_cert_file=/etc/postgres-tls/server.crt
- -c
- ssl_key_file=/etc/postgres-tls/server.key
- -c
- ssl_ca_file=/etc/postgres-tls/ca.crt
- -c
- ssl_min_protocol_version={{ $tls.minProtocolVersion | default "TLSv1.3" }}
{{- if ($tls.hba | default dict).managed }}
- -c
- hba_file=/etc/postgres-hba/pg_hba.conf
{{- end }}
{{- end }}

{{/* Projected volume for a chart Postgres: its server certificate, the CA, and
     the replication client certificate (used when this instance is a standby).
     0640 + fsGroup 999: root-owned, group-readable, which Postgres and libpq
     both accept for a private key. Files update in place on rotation, so a
     pg_reload_conf() picks up new certificates without a restart.
     $ = root context, .server = the server Secret name. */}}
{{- define "mcp.pgTls.serverVolume" -}}
- name: postgres-tls
  projected:
    defaultMode: 0640
    sources:
      - secret:
          name: {{ .server }}
          items:
            - { key: tls.crt, path: server.crt }
            - { key: tls.key, path: server.key }
            - { key: ca.crt,  path: ca.crt }
      - secret:
          name: {{ include "mcp.pgTls.replicationSecret" .root }}
          items:
            - { key: tls.crt, path: replication.crt }
            - { key: tls.key, path: replication.key }
{{- if ((.root.Values.postgresql.tls | default dict).hba | default dict).managed }}
- name: postgres-hba
  configMap:
    name: {{ include "mcp.fullname" .root }}-postgres-hba
{{- end }}
{{- end }}
{{- define "mcp.pgTls.serverMounts" -}}
- name: postgres-tls
  mountPath: /etc/postgres-tls
  readOnly: true
{{- if ((.Values.postgresql.tls | default dict).hba | default dict).managed }}
- name: postgres-hba
  mountPath: /etc/postgres-hba
  readOnly: true
{{- end }}
{{- end }}
