#version 460
#extension GL_EXT_buffer_reference : require

// A port's picture over the game's (overlay.odin), its colour multiplied by
// its alpha for the blend.

layout(buffer_reference, std430, buffer_reference_align = 4) readonly buffer Words {
	uint w[];
};

layout(push_constant) uniform PC {
	Words px;
	ivec2 size; // the picture
	ivec2 at; // where it goes in the window, and how large
	ivec2 shown;
	float shade;
} pc;

layout(location = 0) out vec4 color;

vec4 texel(ivec2 p) {
	p = clamp(p, ivec2(0), pc.size - 1);
	vec4 c = unpackUnorm4x8(pc.px.w[p.y * pc.size.x + p.x]).bgra;
	return vec4(c.rgb * c.a, c.a);
}

void main() {
	color = vec4(0.0, 0.0, 0.0, pc.shade);
	vec2 d = gl_FragCoord.xy - vec2(pc.at);
	if (any(lessThan(d, vec2(0.0))) || any(greaterThanEqual(d, vec2(pc.shown)))) return;
	// Enlarged pixels stay whole, with an edge one window pixel wide: at a
	// whole multiple each is an exact square, at another size none is wider
	// than the next. Shrunk, this is linear filtering.
	vec2 per = vec2(pc.shown) / vec2(pc.size);
	vec2 t = d / per - 0.5;
	vec2 i = floor(t);
	vec2 f = clamp((t - i - 0.5) * max(per, vec2(1.0)) + 0.5, 0.0, 1.0);
	ivec2 p = ivec2(i);
	vec4 c = mix(
		mix(texel(p), texel(p + ivec2(1, 0)), f.x),
		mix(texel(p + ivec2(0, 1)), texel(p + ivec2(1, 1)), f.x),
		f.y
	);
	color = c + color * (1.0 - c.a);
}
