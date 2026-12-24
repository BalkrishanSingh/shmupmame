// license:BSD-3-Clause
#version 120
uniform vec2 color_texture_sz;
uniform vec2 color_texture_pow2_sz;
varying vec2 vTexCoord;

void main()
{
    gl_Position = ftransform();
    vTexCoord = gl_MultiTexCoord0.xy * color_texture_pow2_sz / color_texture_sz;
}
