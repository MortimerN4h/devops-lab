{{/*
Helpers: small named templates reused by the other files with {{ include "odoo.xxx" . }}.
Files whose name starts with "_" are not rendered into Kubernetes objects.
*/}}

{{/* Object name: the release name ("helm install odoo ..." -> "odoo"). */}}
{{- define "odoo.fullname" -}}
{{- .Release.Name | trunc 63 | trimSuffix "-" -}}
{{- end -}}

{{/* Labels that select the pods. Must never change after install (a Deployment selector is immutable). */}}
{{- define "odoo.selectorLabels" -}}
app.kubernetes.io/name: {{ .Chart.Name }}
app.kubernetes.io/instance: {{ .Release.Name }}
{{- end -}}

{{/* All labels: selector labels + informative ones (recommended Kubernetes labels). */}}
{{- define "odoo.labels" -}}
{{ include "odoo.selectorLabels" . }}
app.kubernetes.io/version: {{ .Chart.AppVersion | quote }}
app.kubernetes.io/managed-by: {{ .Release.Service }}
helm.sh/chart: {{ .Chart.Name }}-{{ .Chart.Version }}
{{- end -}}

{{/* PG* environment variables: read by Odoo 20 itself, by psql, and by the image's wait-for-psql.py. */}}
{{- define "odoo.dbEnv" -}}
- name: PGHOST
  value: {{ .Values.database.host | quote }}
- name: PGPORT
  value: {{ .Values.database.port | quote }}
- name: PGDATABASE
  value: {{ .Values.database.name | quote }}
- name: PGUSER
  valueFrom:
    secretKeyRef:
      name: {{ .Values.database.existingSecret }}
      key: username
- name: PGPASSWORD
  valueFrom:
    secretKeyRef:
      name: {{ .Values.database.existingSecret }}
      key: password
{{- end -}}
