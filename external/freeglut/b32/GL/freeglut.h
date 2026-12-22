/* Bridge32's stand-in for freeglut's public header, for the freeglut 2.8.0 files in external/freeglut: the shapes, the
 * teapot and the bitmap and stroke fonts, drawn with the host's OpenGL into the context current on the guest's
 * thread. core/appkit/glut.mm calls them under the b32fg_ names below, for the GLUT calls a guest makes. */
#ifndef B32_FREEGLUT_H
#define B32_FREEGLUT_H

#define GL_SILENCE_DEPRECATION 1
#include <OpenGL/gl.h>

#define FGAPIENTRY

/* The font numbers of freeglut_std.h, which are also those of Apple's glut.h without its data symbols. */
#define GLUT_STROKE_ROMAN ((void *)0x0000)
#define GLUT_STROKE_MONO_ROMAN ((void *)0x0001)
#define GLUT_BITMAP_9_BY_15 ((void *)0x0002)
#define GLUT_BITMAP_8_BY_13 ((void *)0x0003)
#define GLUT_BITMAP_TIMES_ROMAN_10 ((void *)0x0004)
#define GLUT_BITMAP_TIMES_ROMAN_24 ((void *)0x0005)
#define GLUT_BITMAP_HELVETICA_10 ((void *)0x0006)
#define GLUT_BITMAP_HELVETICA_12 ((void *)0x0007)
#define GLUT_BITMAP_HELVETICA_18 ((void *)0x0008)

#define glutWireCube b32fg_glutWireCube
#define glutSolidCube b32fg_glutSolidCube
#define glutWireSphere b32fg_glutWireSphere
#define glutSolidSphere b32fg_glutSolidSphere
#define glutWireCone b32fg_glutWireCone
#define glutSolidCone b32fg_glutSolidCone
#define glutWireCylinder b32fg_glutWireCylinder
#define glutSolidCylinder b32fg_glutSolidCylinder
#define glutWireTorus b32fg_glutWireTorus
#define glutSolidTorus b32fg_glutSolidTorus
#define glutWireDodecahedron b32fg_glutWireDodecahedron
#define glutSolidDodecahedron b32fg_glutSolidDodecahedron
#define glutWireOctahedron b32fg_glutWireOctahedron
#define glutSolidOctahedron b32fg_glutSolidOctahedron
#define glutWireTetrahedron b32fg_glutWireTetrahedron
#define glutSolidTetrahedron b32fg_glutSolidTetrahedron
#define glutWireIcosahedron b32fg_glutWireIcosahedron
#define glutSolidIcosahedron b32fg_glutSolidIcosahedron
#define glutWireRhombicDodecahedron b32fg_glutWireRhombicDodecahedron
#define glutSolidRhombicDodecahedron b32fg_glutSolidRhombicDodecahedron
#define glutWireSierpinskiSponge b32fg_glutWireSierpinskiSponge
#define glutSolidSierpinskiSponge b32fg_glutSolidSierpinskiSponge
#define glutWireTeapot b32fg_glutWireTeapot
#define glutSolidTeapot b32fg_glutSolidTeapot
#define glutBitmapCharacter b32fg_glutBitmapCharacter
#define glutBitmapString b32fg_glutBitmapString
#define glutBitmapWidth b32fg_glutBitmapWidth
#define glutBitmapLength b32fg_glutBitmapLength
#define glutBitmapHeight b32fg_glutBitmapHeight
#define glutStrokeCharacter b32fg_glutStrokeCharacter
#define glutStrokeString b32fg_glutStrokeString
#define glutStrokeWidth b32fg_glutStrokeWidth
#define glutStrokeLength b32fg_glutStrokeLength
#define glutStrokeHeight b32fg_glutStrokeHeight

#ifdef __cplusplus
extern "C" {
#endif
void glutWireCube(GLdouble size);
void glutSolidCube(GLdouble size);
void glutWireSphere(GLdouble radius, GLint slices, GLint stacks);
void glutSolidSphere(GLdouble radius, GLint slices, GLint stacks);
void glutWireCone(GLdouble base, GLdouble height, GLint slices, GLint stacks);
void glutSolidCone(GLdouble base, GLdouble height, GLint slices, GLint stacks);
void glutWireCylinder(GLdouble radius, GLdouble height, GLint slices, GLint stacks);
void glutSolidCylinder(GLdouble radius, GLdouble height, GLint slices, GLint stacks);
void glutWireTorus(GLdouble innerRadius, GLdouble outerRadius, GLint sides, GLint rings);
void glutSolidTorus(GLdouble innerRadius, GLdouble outerRadius, GLint sides, GLint rings);
void glutWireDodecahedron(void);
void glutSolidDodecahedron(void);
void glutWireOctahedron(void);
void glutSolidOctahedron(void);
void glutWireTetrahedron(void);
void glutSolidTetrahedron(void);
void glutWireIcosahedron(void);
void glutSolidIcosahedron(void);
void glutWireRhombicDodecahedron(void);
void glutSolidRhombicDodecahedron(void);
void glutWireSierpinskiSponge(int levels, GLdouble offset[3], GLdouble scale);
void glutSolidSierpinskiSponge(int levels, GLdouble offset[3], GLdouble scale);
void glutWireTeapot(GLdouble size);
void glutSolidTeapot(GLdouble size);
void glutBitmapCharacter(void *font, int character);
void glutBitmapString(void *font, const unsigned char *string);
int glutBitmapWidth(void *font, int character);
int glutBitmapLength(void *font, const unsigned char *string);
int glutBitmapHeight(void *font);
void glutStrokeCharacter(void *font, int character);
void glutStrokeString(void *font, const unsigned char *string);
int glutStrokeWidth(void *font, int character);
int glutStrokeLength(void *font, const unsigned char *string);
GLfloat glutStrokeHeight(void *font);
#ifdef __cplusplus
}
#endif

#endif
