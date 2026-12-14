varying vec2 texCoord;

void main()
{
    // Pass the vertex position directly
    gl_Position = ftransform();
    
    // Pass the texture coordinate to the fragment shader
    texCoord = gl_MultiTexCoord0.xy;
}