{{/* Helpers, used with {{ include "fineract.xxx" . }}. Same idea as the Odoo chart. */}}

{{/* Base name = release name ("helm install fineract ..." -> "fineract"). The UI objects add "-web". */}}
{{- define "fineract.fullname" -}}
{{- .Release.Name | trunc 57 | trimSuffix "-" -}}
{{- end -}}

{{/* Selector labels WITHOUT the component; each Deployment adds app.kubernetes.io/component (api or web),
     otherwise the Service of the API would also send traffic to the web pod. */}}
{{- define "fineract.selectorLabels" -}}
app.kubernetes.io/name: {{ .Chart.Name }}
app.kubernetes.io/instance: {{ .Release.Name }}
{{- end -}}

{{- define "fineract.labels" -}}
{{ include "fineract.selectorLabels" . }}
app.kubernetes.io/version: {{ .Chart.AppVersion | quote }}
app.kubernetes.io/managed-by: {{ .Release.Service }}
helm.sh/chart: {{ .Chart.Name }}-{{ .Chart.Version }}
{{- end -}}

{{/* Tolerations + node affinity shared by both Deployments. */}}
{{- define "fineract.placement" -}}
tolerations:
  - key: node.kubernetes.io/not-ready
    operator: Exists
    effect: NoExecute
    tolerationSeconds: {{ .Values.nodeDownTolerationSeconds }}
  - key: node.kubernetes.io/unreachable
    operator: Exists
    effect: NoExecute
    tolerationSeconds: {{ .Values.nodeDownTolerationSeconds }}
{{- if .Values.avoidControlPlane }}
affinity:
  nodeAffinity:
    requiredDuringSchedulingIgnoredDuringExecution:
      nodeSelectorTerms:
        - matchExpressions:
            - key: node-role.kubernetes.io/control-plane
              operator: DoesNotExist
{{- end }}
{{- end -}}
