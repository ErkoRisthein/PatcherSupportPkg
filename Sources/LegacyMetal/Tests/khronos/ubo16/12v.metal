

#include <metal_stdlib>

#define ANGLE_ALWAYS_INLINE __attribute__((always_inline))

ANGLE_ALWAYS_INLINE int ANGLE_int_clamp(int value, int minValue, int maxValue)
{
    return ((value < minValue) ?  minValue : ((value > maxValue) ? maxValue : value));
};

#if TRANSFORM_FEEDBACK_ENABLED
    #define __VERTEX_OUT(args) void
#else
    #define __VERTEX_OUT(args) args
#endif

#pragma clang diagnostic ignored "-Wunused-value"
template <typename T, int N>
ANGLE_ALWAYS_INLINE bool ANGLE_equal(metal::vec<T, N> u, metal::vec<T, N> v)
{
    return metal::all(u == v);
}

template <typename X, typename Y>
ANGLE_ALWAYS_INLINE X ANGLE_rshift(X x, Y y)
{
    return x >> (y & Y(31));
}

#define ANGLE_RASTERIZATION_DISCARD_INDEX     0
#define ANGLE_MULTISAMPLED_RENDERING_INDEX    1
#define ANGLE_DEPTH_WRITE_ENABLED_INDEX       2

constant bool ANGLERasterizerDisabled       [[function_constant(ANGLE_RASTERIZATION_DISCARD_INDEX)]];
constant bool ANGLEMultisampledRendering    [[function_constant(ANGLE_MULTISAMPLED_RENDERING_INDEX)]];
constant bool ANGLEDepthWriteEnabled        [[function_constant(ANGLE_DEPTH_WRITE_ENABLED_INDEX)]];

#define ANGLE_ALPHA0

struct ANGLEDepthRangeParams
{
  float ANGLE_near;
  float ANGLE_far;
  float ANGLE_diff;
};

struct ANGLEUniformBlock
{
  metal::float2 ANGLE_depthRange;
  uint32_t ANGLE_renderArea;
  uint32_t ANGLE_flipXY;
  uint32_t ANGLE_misc;
  int ANGLE_baseInstance;
  metal::uint2 ANGLE_acbBufferOffsets;
  metal::int4 ANGLE_xfbBufferOffsets;
  int ANGLE_xfbVerticesPerInstance;
  uint32_t ANGLE_coverageMask;
  metal::uint2 ANGLE_unused;
};

struct _bBlockE
{
  float _ul;
  metal::uint4 _um;
  metal::bool4 _un;
};

struct _bBlockD
{
  metal::bool4 _ui;
  metal::bool2 _uj;
  metal::float4x4 _uk;
};

struct _usA_0
{
  int _um65;
  metal::int4 _um66;
};

struct _bBlockC
{
  float _ud;
  metal::float4x4 _ue;
  metal::int3 _uf;
  _usA_0 _ug;
  metal::float2 _uh;
};

struct _bBlockB
{
  metal::bool4 _ua;
  metal::int3 _ub;
  metal::float2x2 _uc;
};

struct ANGLE_UniformBuffer
{
  constant _bBlockB * ANGLE__1[[id(0)]];
  constant _bBlockD * ANGLE__2[[id(1)]];
  constant _bBlockE * _ublockE[[id(2)]];
  metal::array<constant _bBlockC *, 3> _ublockC[[id(3)]];
};

struct ANGLE_VertexOut
{
  float _uv_vtxResult;
  metal::float4 gl_Position [[position]];
  float gl_PointSize [[point_size]];
};

struct ANGLE_VertexIn
{
  metal::float4 _ua_position[[attribute(0)]];
};

metal::float4 ANGLE_sc02(float ANGLE_sc03, float ANGLE_sc04, float ANGLE_sc05, float ANGLE_sc06)
{
  metal::float4 ANGLE_sc07 = metal::float4(ANGLE_sc03, ANGLE_sc04, ANGLE_sc05, ANGLE_sc06);
  return ANGLE_sc07;;
}

float _ucompare_float(float ANGLE_sbcb, float ANGLE_sbcc)
{
  float ANGLE_sc08 = (ANGLE_sbcb - ANGLE_sbcc);
  float ANGLE_sc09 = metal::abs(ANGLE_sc08);
  float ANGLE_sc0b;
  if (ANGLE_sc09 < 0.0500000007f)
  {
    ANGLE_sc0b = 1.0f;
  }
  else
  {
    ANGLE_sc0b = 0.0f;
  }
  return ANGLE_sc0b;;
}

float _ucompare_vec2(metal::float2 ANGLE_sbce, metal::float2 ANGLE_sbcf)
{
  float ANGLE_sc0c = _ucompare_float(ANGLE_sbce.x, ANGLE_sbcf.x);
  float ANGLE_sc0d = _ucompare_float(ANGLE_sbce.y, ANGLE_sbcf.y);
  float ANGLE_sc0e = (ANGLE_sc0c * ANGLE_sc0d);
  return ANGLE_sc0e;;
}

float _ucompare_vec4(metal::float4 ANGLE_sbd4, metal::float4 ANGLE_sbd5)
{
  float ANGLE_sc0f = _ucompare_float(ANGLE_sbd4.x, ANGLE_sbd5.x);
  float ANGLE_sc10 = _ucompare_float(ANGLE_sbd4.y, ANGLE_sbd5.y);
  float ANGLE_sc11 = (ANGLE_sc0f * ANGLE_sc10);
  float ANGLE_sc12 = _ucompare_float(ANGLE_sbd4.z, ANGLE_sbd5.z);
  float ANGLE_sc13 = (ANGLE_sc11 * ANGLE_sc12);
  float ANGLE_sc14 = _ucompare_float(ANGLE_sbd4.w, ANGLE_sbd5.w);
  float ANGLE_sc15 = (ANGLE_sc13 * ANGLE_sc14);
  return ANGLE_sc15;;
}

float _ucompare_mat2(metal::float2x2 ANGLE_sbd7, metal::float2x2 ANGLE_sbd8)
{
  float ANGLE_sc16 = _ucompare_vec2(ANGLE_sbd7[0], ANGLE_sbd8[0]);
  float ANGLE_sc17 = _ucompare_vec2(ANGLE_sbd7[1], ANGLE_sbd8[1]);
  float ANGLE_sc18 = (ANGLE_sc16 * ANGLE_sc17);
  return ANGLE_sc18;;
}

float _ucompare_mat4(metal::float4x4 ANGLE_sbe0, metal::float4x4 ANGLE_sbe1)
{
  float ANGLE_sc19 = _ucompare_vec4(ANGLE_sbe0[0], ANGLE_sbe1[0]);
  float ANGLE_sc1a = _ucompare_vec4(ANGLE_sbe0[1], ANGLE_sbe1[1]);
  float ANGLE_sc1b = (ANGLE_sc19 * ANGLE_sc1a);
  float ANGLE_sc1c = _ucompare_vec4(ANGLE_sbe0[2], ANGLE_sbe1[2]);
  float ANGLE_sc1d = (ANGLE_sc1b * ANGLE_sc1c);
  float ANGLE_sc1e = _ucompare_vec4(ANGLE_sbe0[3], ANGLE_sbe1[3]);
  float ANGLE_sc1f = (ANGLE_sc1d * ANGLE_sc1e);
  return ANGLE_sc1f;;
}

float _ucompare_int(int ANGLE_sbe3, int ANGLE_sbe4)
{
  float ANGLE_sc21;
  if (ANGLE_sbe3 == ANGLE_sbe4)
  {
    ANGLE_sc21 = 1.0f;
  }
  else
  {
    ANGLE_sc21 = 0.0f;
  }
  return ANGLE_sc21;;
}

float _ucompare_ivec3(metal::int3 ANGLE_sbe6, metal::int3 ANGLE_sbe7)
{
  float ANGLE_sc23;
  if (ANGLE_equal(ANGLE_sbe6, ANGLE_sbe7))
  {
    ANGLE_sc23 = 1.0f;
  }
  else
  {
    ANGLE_sc23 = 0.0f;
  }
  return ANGLE_sc23;;
}

float _ucompare_ivec4(metal::int4 ANGLE_sbe9, metal::int4 ANGLE_sbea)
{
  float ANGLE_sc25;
  if (ANGLE_equal(ANGLE_sbe9, ANGLE_sbea))
  {
    ANGLE_sc25 = 1.0f;
  }
  else
  {
    ANGLE_sc25 = 0.0f;
  }
  return ANGLE_sc25;;
}

float _ucompare_uvec4(metal::uint4 ANGLE_sbef, metal::uint4 ANGLE_sbf0)
{
  float ANGLE_sc27;
  if (ANGLE_equal(ANGLE_sbef, ANGLE_sbf0))
  {
    ANGLE_sc27 = 1.0f;
  }
  else
  {
    ANGLE_sc27 = 0.0f;
  }
  return ANGLE_sc27;;
}

float _ucompare_bvec2(metal::bool2 ANGLE_sbf2, metal::bool2 ANGLE_sbf3)
{
  float ANGLE_sc29;
  if (ANGLE_equal(ANGLE_sbf2, ANGLE_sbf3))
  {
    ANGLE_sc29 = 1.0f;
  }
  else
  {
    ANGLE_sc29 = 0.0f;
  }
  return ANGLE_sc29;;
}

float _ucompare_bvec4(metal::bool4 ANGLE_sbf5, metal::bool4 ANGLE_sbf6)
{
  float ANGLE_sc2b;
  if (ANGLE_equal(ANGLE_sbf5, ANGLE_sbf6))
  {
    ANGLE_sc2b = 1.0f;
  }
  else
  {
    ANGLE_sc2b = 0.0f;
  }
  return ANGLE_sc2b;;
}

void ANGLE__0_main(constant ANGLE_UniformBuffer & ANGLE_uniformBuffer, thread ANGLE_VertexOut & ANGLE_vertexOut, thread ANGLE_VertexIn & ANGLE_vertexIn)
{
  ANGLE_vertexOut.gl_Position = metal::float4(0.0f, 0.0f, 0.0f, 0.0f);
  ANGLE_vertexOut._uv_vtxResult = 0.0f;
  ANGLE_vertexOut.gl_Position = ANGLE_vertexIn._ua_position;
  float ANGLE_sbf8 = 1.0f;
  float ANGLE_sc2c = _ucompare_bvec4((*ANGLE_uniformBuffer.ANGLE__1)._ua, metal::bool4(false, true, true, false));
  ANGLE_sbf8 *= ANGLE_sc2c;
  float ANGLE_sc2d = _ucompare_ivec3((*ANGLE_uniformBuffer.ANGLE__1)._ub, metal::int3(-4, 8, 4));
  ANGLE_sbf8 *= ANGLE_sc2d;
  float ANGLE_sc2e = _ucompare_mat2((*ANGLE_uniformBuffer.ANGLE__1)._uc, metal::float2x2(-1.0f, 9.0f, 5.0f, 4.0f));
  ANGLE_sbf8 *= ANGLE_sc2e;
  float ANGLE_sc2f = _ucompare_mat4((*ANGLE_uniformBuffer._ublockC[0])._ue, metal::float4x4(-7.0f, 2.0f, 2.0f, -6.0f, -2.0f, 9.0f, -5.0f, -4.0f, 8.0f, -5.0f, -6.0f, 2.0f, -5.0f, 4.0f, 7.0f, 7.0f));
  ANGLE_sbf8 *= ANGLE_sc2f;
  float ANGLE_sc30 = _ucompare_ivec3((*ANGLE_uniformBuffer._ublockC[0])._uf, metal::int3(-1, -1, 3));
  ANGLE_sbf8 *= ANGLE_sc30;
  float ANGLE_sc31 = _ucompare_int((*ANGLE_uniformBuffer._ublockC[0])._ug._um65, 0);
  ANGLE_sbf8 *= ANGLE_sc31;
  float ANGLE_sc32 = _ucompare_ivec4((*ANGLE_uniformBuffer._ublockC[0])._ug._um66, metal::int4(8, -3, 9, 0));
  ANGLE_sbf8 *= ANGLE_sc32;
  float ANGLE_sc33 = _ucompare_vec2((*ANGLE_uniformBuffer._ublockC[0])._uh, metal::float2(-5.0f, 6.0f));
  ANGLE_sbf8 *= ANGLE_sc33;
  float ANGLE_sc34 = _ucompare_mat4((*ANGLE_uniformBuffer._ublockC[1])._ue, metal::float4x4(9.0f, 0.0f, -3.0f, -7.0f, 7.0f, 0.0f, 4.0f, 3.0f, -6.0f, 4.0f, -3.0f, -1.0f, 4.0f, 3.0f, -4.0f, 0.0f));
  ANGLE_sbf8 *= ANGLE_sc34;
  float ANGLE_sc35 = _ucompare_ivec3((*ANGLE_uniformBuffer._ublockC[1])._uf, metal::int3(5, 8, 9));
  ANGLE_sbf8 *= ANGLE_sc35;
  float ANGLE_sc36 = _ucompare_int((*ANGLE_uniformBuffer._ublockC[1])._ug._um65, -9);
  ANGLE_sbf8 *= ANGLE_sc36;
  float ANGLE_sc37 = _ucompare_ivec4((*ANGLE_uniformBuffer._ublockC[1])._ug._um66, metal::int4(8, 7, -7, 4));
  ANGLE_sbf8 *= ANGLE_sc37;
  float ANGLE_sc38 = _ucompare_vec2((*ANGLE_uniformBuffer._ublockC[1])._uh, metal::float2(-2.0f, 6.0f));
  ANGLE_sbf8 *= ANGLE_sc38;
  float ANGLE_sc39 = _ucompare_mat4((*ANGLE_uniformBuffer._ublockC[2])._ue, metal::float4x4(-7.0f, -6.0f, 5.0f, 2.0f, -9.0f, 2.0f, 4.0f, 6.0f, 2.0f, 5.0f, -7.0f, -1.0f, 5.0f, 8.0f, -6.0f, -4.0f));
  ANGLE_sbf8 *= ANGLE_sc39;
  float ANGLE_sc3a = _ucompare_ivec3((*ANGLE_uniformBuffer._ublockC[2])._uf, metal::int3(8, 6, -1));
  ANGLE_sbf8 *= ANGLE_sc3a;
  float ANGLE_sc3b = _ucompare_int((*ANGLE_uniformBuffer._ublockC[2])._ug._um65, 5);
  ANGLE_sbf8 *= ANGLE_sc3b;
  float ANGLE_sc3c = _ucompare_ivec4((*ANGLE_uniformBuffer._ublockC[2])._ug._um66, metal::int4(0, 6, 2, 3));
  ANGLE_sbf8 *= ANGLE_sc3c;
  float ANGLE_sc3d = _ucompare_vec2((*ANGLE_uniformBuffer._ublockC[2])._uh, metal::float2(-4.0f, 9.0f));
  ANGLE_sbf8 *= ANGLE_sc3d;
  float ANGLE_sc3e = _ucompare_bvec4((*ANGLE_uniformBuffer.ANGLE__2)._ui, metal::bool4(true, true, true, true));
  ANGLE_sbf8 *= ANGLE_sc3e;
  float ANGLE_sc3f = _ucompare_bvec2((*ANGLE_uniformBuffer.ANGLE__2)._uj, metal::bool2(true, false));
  ANGLE_sbf8 *= ANGLE_sc3f;
  float ANGLE_sc40 = _ucompare_mat4((*ANGLE_uniformBuffer.ANGLE__2)._uk, metal::float4x4(-8.0f, -6.0f, 0.0f, 1.0f, 3.0f, -8.0f, -4.0f, 5.0f, -2.0f, 0.0f, -2.0f, -8.0f, 2.0f, 4.0f, 4.0f, 6.0f));
  ANGLE_sbf8 *= ANGLE_sc40;
  float ANGLE_sc41 = _ucompare_float((*ANGLE_uniformBuffer._ublockE)._ul, -7.0f);
  ANGLE_sbf8 *= ANGLE_sc41;
  float ANGLE_sc42 = _ucompare_uvec4((*ANGLE_uniformBuffer._ublockE)._um, metal::uint4(0u, 8u, 3u, 8u));
  ANGLE_sbf8 *= ANGLE_sc42;
  float ANGLE_sc43 = _ucompare_bvec4((*ANGLE_uniformBuffer._ublockE)._un, metal::bool4(false, true, true, false));
  ANGLE_sbf8 *= ANGLE_sc43;
  ANGLE_vertexOut._uv_vtxResult = ANGLE_sbf8;
}

vertex __VERTEX_OUT(ANGLE_VertexOut)  main0(constant ANGLE_UniformBuffer & ANGLE_uniformBuffer [[buffer(24)]], ANGLE_VertexIn ANGLE_vertexIn [[stage_in]], constant ANGLEUniformBlock & ANGLE_angleUniforms [[buffer(17)]], uint32_t ANGLE_instanceIdMod [[instance_id]], uint32_t ANGLE_baseInstance [[base_instance]], uint32_t ANGLE_vertexIDMetal [[vertex_id]]  )
{
  ANGLE_VertexOut ANGLE_vertexOut;
  {
    ANGLE_vertexOut.gl_PointSize = 1.0f;
    ANGLE__0_main(ANGLE_uniformBuffer, ANGLE_vertexOut, ANGLE_vertexIn);
    
    float ANGLE_sc45;
    if (ANGLE_angleUniforms.ANGLE_depthRange.y < ANGLE_angleUniforms.ANGLE_depthRange.x)
    {
      ANGLE_sc45 = -1.0f;
    }
    else
    {
      ANGLE_sc45 = 1.0f;
    }
    ANGLE_vertexOut.gl_Position.z = (ANGLE_vertexOut.gl_Position.z * ANGLE_sc45);
    uint32_t ANGLE_sc47 = ANGLE_rshift(ANGLE_angleUniforms.ANGLE_misc, 20u);
    uint32_t ANGLE_sc48 = (ANGLE_sc47 & 1u);
    bool ANGLE_sc49 = bool(ANGLE_sc48);
    if (ANGLE_sc49)
    {
      float ANGLE_sc4a = (ANGLE_vertexOut.gl_Position.z + ANGLE_vertexOut.gl_Position.w);
      ANGLE_vertexOut.gl_Position.z = (ANGLE_sc4a * 0.5f);
    } else {}
    metal::float4 ANGLE_sc4c = metal::unpack_snorm4x8_to_float(ANGLE_angleUniforms.ANGLE_flipXY);
    ANGLE_vertexOut.gl_Position.y = (ANGLE_vertexOut.gl_Position.y * ANGLE_sc4c.w);
    if (ANGLERasterizerDisabled)
    {
      ANGLE_vertexOut.gl_Position = ANGLE_sc02(-3.0f, -3.0f, -3.0f, 1.0f);
    } else {}
  }
  #if TRANSFORM_FEEDBACK_ENABLED
  return;
  #else
  return ANGLE_vertexOut;
  #endif

}

