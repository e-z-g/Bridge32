/* Bridge32's stand-in for freeglut's internal header: only what the shape, teapot and font files use. The font
 * structures are freeglut 2.8.0's. Bridge32's GLUT is always set up before a guest can call these, so the check for
 * glutInit is empty, and a font number freeglut does not know draws nothing. */
#ifndef B32_FREEGLUT_INTERNAL_H
#define B32_FREEGLUT_INTERNAL_H

#include <math.h>
#include <stdlib.h>
#include <string.h>

#define FREEGLUT_EXIT_IF_NOT_INITIALISED(string)
#define freeglut_return_if_fail(expr) \
    if (!(expr)) return;
#define freeglut_return_val_if_fail(expr, val) \
    if (!(expr)) return (val);
#define fgWarning(...) ((void)0)
#define fgError(...) abort()

typedef struct tagSFG_Font SFG_Font;
struct tagSFG_Font {
    char *Name;
    int Quantity;
    int Height;
    const GLubyte **Characters;
    float xorig, yorig;
};

typedef struct tagSFG_StrokeVertex SFG_StrokeVertex;
struct tagSFG_StrokeVertex {
    GLfloat X, Y;
};

typedef struct tagSFG_StrokeStrip SFG_StrokeStrip;
struct tagSFG_StrokeStrip {
    int Number;
    const SFG_StrokeVertex *Vertices;
};

typedef struct tagSFG_StrokeChar SFG_StrokeChar;
struct tagSFG_StrokeChar {
    GLfloat Right;
    int Number;
    const SFG_StrokeStrip *Strips;
};

typedef struct tagSFG_StrokeFont SFG_StrokeFont;
struct tagSFG_StrokeFont {
    char *Name;
    int Quantity;
    GLfloat Height;
    const SFG_StrokeChar **Characters;
};

#endif
