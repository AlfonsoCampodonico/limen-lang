{{/* Written by `limen deploy`. */}}
{{- define "shop-orders.name" }}
{{- $name := .Values.fullnameOverride }}
{{- if not $name }}
{{- $name = ternary .Release.Name (printf "%s-shop-orders" .Release.Name) (contains "shop-orders" .Release.Name) }}
{{- end }}
{{- $name | trunc 57 | trimSuffix "-" }}
{{- end }}
{{- define "shop-orders.image" }}
{{- .Values.image.repository }}{{ if .Values.image.digest }}@{{ .Values.image.digest }}{{ else }}:{{ .Values.image.tag }}{{ end }}
{{- end }}
