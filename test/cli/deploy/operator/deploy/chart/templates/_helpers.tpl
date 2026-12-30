{{/* Written by `limen deploy`. */}}
{{- define "sites.name" }}
{{- "sites" }}
{{- end }}
{{- define "sites.image" }}
{{- .Values.image.repository }}{{ if .Values.image.digest }}@{{ .Values.image.digest }}{{ else }}:{{ .Values.image.tag }}{{ end }}
{{- end }}
