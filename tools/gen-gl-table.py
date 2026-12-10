#!/usr/bin/env python3
"""Generates core/gl/opengl_table.inc, the table of desktop OpenGL functions
for core/gl/opengl.mm, from the macOS SDK's gl.h and glext.h.

    tools/gen-gl-table.py > core/gl/opengl_table.inc

Functions a 32-bit guest can't call through the table (64-bit integer or
sync-object arguments) are left out; glMapBuffer and friends, which return
host pointers, are left to hand-written thunks.
"""
import re
import subprocess

SDK = subprocess.check_output(["xcrun", "--sdk", "macosx", "--show-sdk-path"], text=True).strip()
# gl3.h and gl3ext.h for the core profile's calls (OpenGL 3.2-4.1: glColorMaski, glBlendEquationi...), which Unity 5
# players on a core context use; a name already declared in the first two keeps its first declaration.
HEADERS = [f"{SDK}/System/Library/Frameworks/OpenGL.framework/Headers/{h}" for h in ("gl.h", "glext.h", "gl3.h", "gl3ext.h")]

# Vertex array pointers and index pointers: offsets when a buffer is bound.
ARRAY = {"glVertexPointer", "glNormalPointer", "glColorPointer", "glIndexPointer", "glTexCoordPointer",
         "glEdgeFlagPointer", "glFogCoordPointer", "glFogCoordPointerEXT", "glSecondaryColorPointer",
         "glSecondaryColorPointerEXT", "glVertexAttribPointer", "glVertexAttribPointerARB", "glInterleavedArrays"}
ELEMENT = {"glDrawElements", "glDrawRangeElements", "glDrawRangeElementsEXT", "glDrawElementsBaseVertex",
           "glDrawRangeElementsBaseVertex", "glDrawElementsInstancedBaseVertex", "glDrawElementsInstancedARB",
           "glDrawElementsInstancedEXT", "glDrawElementsInstanced"}
SKIP = {"glMapBuffer", "glMapBufferARB", "glMapBufferRange", "glMapObjectBufferATI", "glCompileShader", "glShaderSource",
        "glCompileShaderARB", "glShaderSourceARB", "glProgramStringARB", "glGetStringi"}

# A byte or short argument has its own code: arm64 callers widen them to 32 bits and the host's functions rely
# on it, while an i386 guest leaves whatever was there in the rest of the stack slot (Plobb!'s glColor4ub, from
# movb stores, was a bus error inside OpenGL).
INTEGER = {"GLint": "i", "GLsizei": "i", "GLshort": "w", "GLbyte": "c", "GLclampx": "i", "GLfixed": "i",
           "GLenum": "u", "GLuint": "u", "GLbitfield": "u", "GLboolean": "C", "GLubyte": "C", "GLushort": "W",
           "GLfloat": "f", "GLclampf": "f", "GLdouble": "d", "GLclampd": "d",
           "GLintptr": "z", "GLsizeiptr": "z", "GLintptrARB": "z", "GLsizeiptrARB": "z",
           # On the Mac a GLhandleARB is a pointer whose value is the object's name, so a program can make
           # a shader with the ARB calls and use it with the core ones: the guest's 32-bit value, widened.
           "GLhandleARB": "z"}
RETURNS = dict(INTEGER, GLboolean="B", GLubyte="u", GLushort="u", GLshort="i", GLbyte="i", void="v")


def code(tokens, is_return, name, index):
    text = " ".join(t for t in tokens if t != "const")
    if "*" in text:
        if is_return:
            return "s" if "GLubyte" in text else None
        if name in ARRAY and index == ARRAY_POSITION.get(name, -1):
            return "a"
        if name in ELEMENT and index == ELEMENT_POSITION.get(name, -1):
            return "e"
        if STRINGS.get(name) == index:
            return "S"
        return "p"
    return (RETURNS if is_return else INTEGER).get(text)


# Arrays of guest C strings, whose length is the argument before them.
STRINGS = {"glShaderSourceARB": 2, "glTransformFeedbackVaryings": 2,
           "glTransformFeedbackVaryingsEXT": 2, "glGetUniformIndices": 2}

# Which argument is the array or index pointer.
ARRAY_POSITION = {n: 3 for n in ARRAY}
ARRAY_POSITION.update({"glNormalPointer": 2, "glIndexPointer": 2, "glEdgeFlagPointer": 1, "glFogCoordPointer": 2,
                       "glFogCoordPointerEXT": 2, "glVertexAttribPointer": 5, "glVertexAttribPointerARB": 5,
                       "glInterleavedArrays": 2})
ELEMENT_POSITION = {n: 3 for n in ELEMENT}
ELEMENT_POSITION.update({"glDrawRangeElements": 5, "glDrawRangeElementsEXT": 5, "glDrawRangeElementsBaseVertex": 5})

# gl.h and glext.h declare "extern void glFoo (...)", gl3.h "GLAPI void APIENTRY glFoo (...)".
proto = re.compile(r"^(?:extern|GLAPI)\s+([\w\s*]+?)\s*(?:\bAPIENTRY\s+)?\b(gl[A-Z]\w+)\s*\(([^)]*)\)", re.M)
seen, skipped, rows = set(), [], []
for header in HEADERS:
    for ret, name, args in proto.findall(open(header).read()):
        if name in seen or name in SKIP:
            continue
        seen.add(name)
        result = code(ret.replace("*", " * ").split(), True, name, -1)
        words = []
        ok = result is not None
        if args.strip() not in ("", "void"):
            for i, arg in enumerate(args.split(",")):
                tokens = arg.replace("*", " * ").split()
                # Drop the parameter's name when it has one.
                if tokens and tokens[-1] != "*" and len(tokens) > 1:
                    tokens = tokens[:-1]
                c = code(tokens, False, name, i)
                if c is None:
                    ok = False
                    break
                words.append(c)
        if ok:
            rows.append((name, f"{result}:{''.join(words)}"))
        else:
            skipped.append(name)

print("// Generated by tools/gen-gl-table.py; do not edit.")
if skipped:
    print("// Left out, not callable through the table: " + " ".join(sorted(skipped)))
for name, sig in sorted(rows):
    print(f'    {{"{name}", "{sig}"}},')
