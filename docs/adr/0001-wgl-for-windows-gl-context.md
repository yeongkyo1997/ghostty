# WGL for the Windows OpenGL context

The OpenGL renderer gets its context from Mesa's surfaceless EGL, which Windows does not have. The Win32 app runtime creates a desktop OpenGL 4.3 core context through WGL instead, chosen per platform in the renderer's GL device, so the existing renderer and its shaders run unchanged on the vendor's native driver.

## Considered Options

- **ANGLE**: provides EGL on Windows, but only OpenGL ES. Ghostty requires desktop OpenGL 4.3 core, so the shaders and renderer would need porting.
- **A new Direct3D 11 renderer**: the most native result, but a whole new renderer backend, the size of the Metal one. Out of scope for the single-window MVP; may be revisited later.
