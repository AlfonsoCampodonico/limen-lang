{{/* Written by `limen deploy`. */}}
{{- define "orders.name" }}
{{- $name := .Values.fullnameOverride }}
{{- if not $name }}
{{- $name = ternary .Release.Name (printf "%s-orders" .Release.Name) (contains "orders" .Release.Name) }}
{{- end }}
{{- $name | trunc 57 | trimSuffix "-" }}
{{- end }}
{{- define "orders.image" }}
{{- .Values.image.repository }}{{ if .Values.image.digest }}@{{ .Values.image.digest }}{{ else }}:{{ .Values.image.tag }}{{ end }}
{{- end }}
