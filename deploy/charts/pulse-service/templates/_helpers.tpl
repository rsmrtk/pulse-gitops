{{- define "ps.name" -}}{{ required "service.name is required" .Values.service.name }}{{- end -}}
{{- define "ps.fqdn" -}}{{ include "ps.name" . }}.{{ .Release.Namespace }}.svc.cluster.local{{- end -}}
{{- define "ps.labels" -}}
app.kubernetes.io/name: {{ include "ps.name" . }}
app.kubernetes.io/part-of: pulse
app.kubernetes.io/managed-by: {{ .Release.Service }}
helm.sh/chart: {{ .Chart.Name }}-{{ .Chart.Version }}
{{- end -}}
{{- define "ps.selector" -}}
app.kubernetes.io/name: {{ include "ps.name" . }}
{{- end -}}
{{- define "ps.image" -}}
{{- $repo := default (printf "pulse/%s" (include "ps.name" .)) .Values.image.repository -}}
{{- $tag := required "image.tag is required" .Values.image.tag -}}
{{- if eq $tag "latest" }}{{ fail "image.tag must not be latest" }}{{ end -}}
{{ required "image.registry is required" .Values.image.registry }}/{{ $repo }}:{{ $tag }}
{{- end -}}
{{- define "ps.host" -}}
{{ default (include "ps.name" .) .Values.ingress.hostPrefix }}.{{ required "ingress.domain is required when ingress is enabled" .Values.ingress.domain }}
{{- end -}}

{{/* "true" when the service gets a public route: enabled, and a domain exists if the route needs one */}}
{{- define "ps.ingress" -}}
{{- if and .Values.ingress.enabled (or .Values.ingress.domain (not .Values.ingress.requireDomain)) -}}true{{- end -}}
{{- end -}}

{{/* the host of the public route; without a domain any host matches */}}
{{- define "ps.edgeHost" -}}
{{- if .Values.ingress.domain -}}{{ include "ps.host" . }}{{- else -}}*{{- end -}}
{{- end -}}
