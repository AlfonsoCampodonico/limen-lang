#include <metal_stdlib>
using namespace metal;
struct Shape { packed_float4 rect, clip; float radius, edge, blur, kind; uint fill, border, uv0, uv1; };
struct V { float4 at [[position]]; float2 p, uv; float2 half_ [[flat]]; float4 clip [[flat]]; float4 how [[flat]]; float4 fill [[flat]], border [[flat]]; };
vertex V v(uint i [[vertex_id]], uint n [[instance_id]], constant Shape *all [[buffer(0)]], constant float4 &win [[buffer(1)]]) {
  constant Shape &s = all[n];
  float2 c = float2(i & 1, i >> 1), at = float2(s.rect[0], s.rect[1]), size = float2(s.rect[2], s.rect[3]);
  float out = s.kind == 1 ? 0 : s.kind == 2 ? s.blur * 1.5 : 1;
  float2 p = at - out + c * (size + 2 * out);
  V o;
  o.at = float4(p.x / win.x * 2 - 1, 1 - p.y / win.y * 2, 0, 1);
  o.p = (p - at - size / 2) * win.z; o.half_ = size / 2 * win.z;
  o.uv = mix(float2(s.uv0 & 65535, s.uv0 >> 16), float2(s.uv1 & 65535, s.uv1 >> 16), c);
  if (s.kind == 3) o.uv = float2(s.edge, s.blur);
  o.clip = float4(s.clip) * win.z; o.how = float4(s.radius * win.z, s.edge * win.z, s.blur * win.z, s.kind);
  o.fill = unpack_unorm4x8_to_float(s.fill); o.border = unpack_unorm4x8_to_float(s.border);
  return o;
}
static float far(float2 p, float2 h, float r) { r = min(r, min(h.x, h.y)); float2 q = abs(p) - h + r; return min(max(q.x, q.y), 0.0) + length(max(q, 0.0)) - r; }
fragment float4 f(V i [[stage_in]], texture2d<float> sheet [[texture(0)]], texture2d<float> pic [[texture(1)]]) {
  if (i.at.x < i.clip.x || i.at.y < i.clip.y || i.at.x >= i.clip.z || i.at.y >= i.clip.w) discard_fragment();
  constexpr sampler s(coord::pixel, filter::linear);
  if (i.how.w == 3) {
    constexpr sampler t(coord::normalized, filter::linear, mip_filter::linear, address::clamp_to_edge);
    return pic.sample(t, i.uv + (i.p / i.half_ / 2 + 0.5) * (1 - 2 * i.uv)) * saturate(0.5 - far(i.p, i.half_, i.how.x)) * i.fill.a;
  }
  float a, b = 0;
  if (i.how.w == 1) a = sheet.sample(s, i.uv).r;
  else {
    float d = far(i.p, i.half_, i.how.x);
    if (i.how.w == 2) { float x = d / (i.how.z * 0.7); float t = 1 / (1 + 0.47047 * abs(x)); float e = 1 - t * (0.3480242 + t * (-0.0958798 + t * 0.7478556)) * exp(-x * x); a = 0.5 * (1 - sign(x) * e); }
    else { float all = saturate(0.5 - d); a = i.how.y > 0 ? saturate(0.5 - d - i.how.y) : all; b = all - a; }
  }
  float fa = a * i.fill.a, ba = b * i.border.a;
  return float4(i.fill.rgb * fa + i.border.rgb * ba, fa + ba);
}
