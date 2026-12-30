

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
  metal::array<metal::float3x2, 6> _ul;
};

struct _bBlockD
{
  metal::int4 _ui;
  metal::uint3 _uj;
  metal::array<metal::uint4, 7> _uk;
};

struct _bBlockC
{
  metal::bool4 _uf;
  metal::float3x3 _ug;
  metal::int2 _uh;
};

struct _usA_0
{
  metal::array<metal::float2x2, 8> _um65;
  metal::int2 _um66;
};

struct _bBlockB
{
  metal::int2 _ua;
  metal::float2 _ub;
  metal::array<metal::int4, 3> _uc;
  metal::uint3 _ud;
  metal::array<_usA_0, 6> _ue;
};

struct ANGLE_UniformBuffer
{
  constant _bBlockB * _ublockB[[id(0)]];
  constant _bBlockC * ANGLE__1[[id(1)]];
  constant _bBlockD * _ublockD[[id(2)]];
  constant _bBlockE * _ublockE[[id(3)]];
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

metal::float4 ANGLE_sbfc(float ANGLE_sbfd, float ANGLE_sbfe, float ANGLE_sbff, float ANGLE_sc00)
{
  metal::float4 ANGLE_sc01 = metal::float4(ANGLE_sbfd, ANGLE_sbfe, ANGLE_sbff, ANGLE_sc00);
  return ANGLE_sc01;;
}

float _ucompare_float(float ANGLE_sbc8, float ANGLE_sbc9)
{
  float ANGLE_sc02 = (ANGLE_sbc8 - ANGLE_sbc9);
  float ANGLE_sc03 = metal::abs(ANGLE_sc02);
  float ANGLE_sc05;
  if (ANGLE_sc03 < 0.0500000007f)
  {
    ANGLE_sc05 = 1.0f;
  }
  else
  {
    ANGLE_sc05 = 0.0f;
  }
  return ANGLE_sc05;;
}

float _ucompare_vec2(metal::float2 ANGLE_sbcb, metal::float2 ANGLE_sbcc)
{
  float ANGLE_sc06 = _ucompare_float(ANGLE_sbcb.x, ANGLE_sbcc.x);
  float ANGLE_sc07 = _ucompare_float(ANGLE_sbcb.y, ANGLE_sbcc.y);
  float ANGLE_sc08 = (ANGLE_sc06 * ANGLE_sc07);
  return ANGLE_sc08;;
}

float _ucompare_mat2(metal::float2x2 ANGLE_sbd1, metal::float2x2 ANGLE_sbd2)
{
  float ANGLE_sc09 = _ucompare_vec2(ANGLE_sbd1[0], ANGLE_sbd2[0]);
  float ANGLE_sc0a = _ucompare_vec2(ANGLE_sbd1[1], ANGLE_sbd2[1]);
  float ANGLE_sc0b = (ANGLE_sc09 * ANGLE_sc0a);
  return ANGLE_sc0b;;
}

float _ucompare_mat3x2(metal::float3x2 ANGLE_sbd7, metal::float3x2 ANGLE_sbd8)
{
  float ANGLE_sc0c = _ucompare_vec2(ANGLE_sbd7[0], ANGLE_sbd8[0]);
  float ANGLE_sc0d = _ucompare_vec2(ANGLE_sbd7[1], ANGLE_sbd8[1]);
  float ANGLE_sc0e = (ANGLE_sc0c * ANGLE_sc0d);
  float ANGLE_sc0f = _ucompare_vec2(ANGLE_sbd7[2], ANGLE_sbd8[2]);
  float ANGLE_sc10 = (ANGLE_sc0e * ANGLE_sc0f);
  return ANGLE_sc10;;
}

float _ucompare_ivec2(metal::int2 ANGLE_sbdd, metal::int2 ANGLE_sbde)
{
  float ANGLE_sc12;
  if (ANGLE_equal(ANGLE_sbdd, ANGLE_sbde))
  {
    ANGLE_sc12 = 1.0f;
  }
  else
  {
    ANGLE_sc12 = 0.0f;
  }
  return ANGLE_sc12;;
}

float _ucompare_ivec4(metal::int4 ANGLE_sbe3, metal::int4 ANGLE_sbe4)
{
  float ANGLE_sc14;
  if (ANGLE_equal(ANGLE_sbe3, ANGLE_sbe4))
  {
    ANGLE_sc14 = 1.0f;
  }
  else
  {
    ANGLE_sc14 = 0.0f;
  }
  return ANGLE_sc14;;
}

float _ucompare_uvec3(metal::uint3 ANGLE_sbe9, metal::uint3 ANGLE_sbea)
{
  float ANGLE_sc16;
  if (ANGLE_equal(ANGLE_sbe9, ANGLE_sbea))
  {
    ANGLE_sc16 = 1.0f;
  }
  else
  {
    ANGLE_sc16 = 0.0f;
  }
  return ANGLE_sc16;;
}

void ANGLE__0_main(constant ANGLE_UniformBuffer & ANGLE_uniformBuffer, thread ANGLE_VertexOut & ANGLE_vertexOut, thread ANGLE_VertexIn & ANGLE_vertexIn)
{
  ANGLE_vertexOut.gl_Position = metal::float4(0.0f, 0.0f, 0.0f, 0.0f);
  ANGLE_vertexOut._uv_vtxResult = 0.0f;
  ANGLE_vertexOut.gl_Position = ANGLE_vertexIn._ua_position;
  float ANGLE_sbf2 = 1.0f;
  float ANGLE_sc17 = _ucompare_ivec2((*ANGLE_uniformBuffer._ublockB)._ua, metal::int2(-1, 7));
  ANGLE_sbf2 *= ANGLE_sc17;
  float ANGLE_sc18 = _ucompare_vec2((*ANGLE_uniformBuffer._ublockB)._ub, metal::float2(-1.0f, 1.0f));
  ANGLE_sbf2 *= ANGLE_sc18;
  float ANGLE_sc19 = _ucompare_uvec3((*ANGLE_uniformBuffer._ublockB)._ud, metal::uint3(4u, 8u, 1u));
  ANGLE_sbf2 *= ANGLE_sc19;
  float ANGLE_sc1a = _ucompare_mat2((*ANGLE_uniformBuffer._ublockB)._ue[0]._um65[0], metal::float2x2(-4.0f, 8.0f, -5.0f, -6.0f));
  ANGLE_sbf2 *= ANGLE_sc1a;
  float ANGLE_sc1b = _ucompare_mat2((*ANGLE_uniformBuffer._ublockB)._ue[0]._um65[1], metal::float2x2(2.0f, -5.0f, 4.0f, 7.0f));
  ANGLE_sbf2 *= ANGLE_sc1b;
  float ANGLE_sc1c = _ucompare_mat2((*ANGLE_uniformBuffer._ublockB)._ue[0]._um65[2], metal::float2x2(7.0f, -1.0f, -1.0f, 3.0f));
  ANGLE_sbf2 *= ANGLE_sc1c;
  float ANGLE_sc1d = _ucompare_mat2((*ANGLE_uniformBuffer._ublockB)._ue[0]._um65[3], metal::float2x2(0.0f, 8.0f, -3.0f, 9.0f));
  ANGLE_sbf2 *= ANGLE_sc1d;
  float ANGLE_sc1e = _ucompare_mat2((*ANGLE_uniformBuffer._ublockB)._ue[0]._um65[4], metal::float2x2(0.0f, -5.0f, 6.0f, 5.0f));
  ANGLE_sbf2 *= ANGLE_sc1e;
  float ANGLE_sc1f = _ucompare_mat2((*ANGLE_uniformBuffer._ublockB)._ue[0]._um65[5], metal::float2x2(9.0f, 0.0f, -3.0f, -7.0f));
  ANGLE_sbf2 *= ANGLE_sc1f;
  float ANGLE_sc20 = _ucompare_mat2((*ANGLE_uniformBuffer._ublockB)._ue[0]._um65[6], metal::float2x2(7.0f, 0.0f, 4.0f, 3.0f));
  ANGLE_sbf2 *= ANGLE_sc20;
  float ANGLE_sc21 = _ucompare_mat2((*ANGLE_uniformBuffer._ublockB)._ue[0]._um65[7], metal::float2x2(-6.0f, 4.0f, -3.0f, -1.0f));
  ANGLE_sbf2 *= ANGLE_sc21;
  float ANGLE_sc22 = _ucompare_ivec2((*ANGLE_uniformBuffer._ublockB)._ue[0]._um66, metal::int2(4, 3));
  ANGLE_sbf2 *= ANGLE_sc22;
  float ANGLE_sc23 = _ucompare_mat2((*ANGLE_uniformBuffer._ublockB)._ue[1]._um65[0], metal::float2x2(-4.0f, 0.0f, 5.0f, 8.0f));
  ANGLE_sbf2 *= ANGLE_sc23;
  float ANGLE_sc24 = _ucompare_mat2((*ANGLE_uniformBuffer._ublockB)._ue[1]._um65[1], metal::float2x2(9.0f, -9.0f, 8.0f, 7.0f));
  ANGLE_sbf2 *= ANGLE_sc24;
  float ANGLE_sc25 = _ucompare_mat2((*ANGLE_uniformBuffer._ublockB)._ue[1]._um65[2], metal::float2x2(-7.0f, 4.0f, -2.0f, 6.0f));
  ANGLE_sbf2 *= ANGLE_sc25;
  float ANGLE_sc26 = _ucompare_mat2((*ANGLE_uniformBuffer._ublockB)._ue[1]._um65[3], metal::float2x2(-3.0f, -7.0f, -6.0f, 5.0f));
  ANGLE_sbf2 *= ANGLE_sc26;
  float ANGLE_sc27 = _ucompare_mat2((*ANGLE_uniformBuffer._ublockB)._ue[1]._um65[4], metal::float2x2(2.0f, -9.0f, 2.0f, 4.0f));
  ANGLE_sbf2 *= ANGLE_sc27;
  float ANGLE_sc28 = _ucompare_mat2((*ANGLE_uniformBuffer._ublockB)._ue[1]._um65[5], metal::float2x2(6.0f, 2.0f, 5.0f, -7.0f));
  ANGLE_sbf2 *= ANGLE_sc28;
  float ANGLE_sc29 = _ucompare_mat2((*ANGLE_uniformBuffer._ublockB)._ue[1]._um65[6], metal::float2x2(-1.0f, 5.0f, 8.0f, -6.0f));
  ANGLE_sbf2 *= ANGLE_sc29;
  float ANGLE_sc2a = _ucompare_mat2((*ANGLE_uniformBuffer._ublockB)._ue[1]._um65[7], metal::float2x2(-4.0f, 8.0f, 6.0f, -1.0f));
  ANGLE_sbf2 *= ANGLE_sc2a;
  float ANGLE_sc2b = _ucompare_ivec2((*ANGLE_uniformBuffer._ublockB)._ue[1]._um66, metal::int2(5, 0));
  ANGLE_sbf2 *= ANGLE_sc2b;
  float ANGLE_sc2c = _ucompare_mat2((*ANGLE_uniformBuffer._ublockB)._ue[2]._um65[0], metal::float2x2(6.0f, 2.0f, 3.0f, -4.0f));
  ANGLE_sbf2 *= ANGLE_sc2c;
  float ANGLE_sc2d = _ucompare_mat2((*ANGLE_uniformBuffer._ublockB)._ue[2]._um65[1], metal::float2x2(9.0f, -3.0f, -5.0f, -2.0f));
  ANGLE_sbf2 *= ANGLE_sc2d;
  float ANGLE_sc2e = _ucompare_mat2((*ANGLE_uniformBuffer._ublockB)._ue[2]._um65[2], metal::float2x2(-1.0f, -6.0f, 2.0f, -8.0f));
  ANGLE_sbf2 *= ANGLE_sc2e;
  float ANGLE_sc2f = _ucompare_mat2((*ANGLE_uniformBuffer._ublockB)._ue[2]._um65[3], metal::float2x2(-6.0f, 0.0f, 1.0f, 3.0f));
  ANGLE_sbf2 *= ANGLE_sc2f;
  float ANGLE_sc30 = _ucompare_mat2((*ANGLE_uniformBuffer._ublockB)._ue[2]._um65[4], metal::float2x2(-8.0f, -4.0f, 5.0f, -2.0f));
  ANGLE_sbf2 *= ANGLE_sc30;
  float ANGLE_sc31 = _ucompare_mat2((*ANGLE_uniformBuffer._ublockB)._ue[2]._um65[5], metal::float2x2(0.0f, -2.0f, -8.0f, 2.0f));
  ANGLE_sbf2 *= ANGLE_sc31;
  float ANGLE_sc32 = _ucompare_mat2((*ANGLE_uniformBuffer._ublockB)._ue[2]._um65[6], metal::float2x2(4.0f, 4.0f, 6.0f, -7.0f));
  ANGLE_sbf2 *= ANGLE_sc32;
  float ANGLE_sc33 = _ucompare_mat2((*ANGLE_uniformBuffer._ublockB)._ue[2]._um65[7], metal::float2x2(0.0f, -3.0f, 7.0f, -1.0f));
  ANGLE_sbf2 *= ANGLE_sc33;
  float ANGLE_sc34 = _ucompare_ivec2((*ANGLE_uniformBuffer._ublockB)._ue[2]._um66, metal::int2(8, 9));
  ANGLE_sbf2 *= ANGLE_sc34;
  float ANGLE_sc35 = _ucompare_mat2((*ANGLE_uniformBuffer._ublockB)._ue[3]._um65[0], metal::float2x2(8.0f, 9.0f, 0.0f, 5.0f));
  ANGLE_sbf2 *= ANGLE_sc35;
  float ANGLE_sc36 = _ucompare_mat2((*ANGLE_uniformBuffer._ublockB)._ue[3]._um65[1], metal::float2x2(3.0f, 1.0f, -4.0f, 1.0f));
  ANGLE_sbf2 *= ANGLE_sc36;
  float ANGLE_sc37 = _ucompare_mat2((*ANGLE_uniformBuffer._ublockB)._ue[3]._um65[2], metal::float2x2(-8.0f, -6.0f, 0.0f, 2.0f));
  ANGLE_sbf2 *= ANGLE_sc37;
  float ANGLE_sc38 = _ucompare_mat2((*ANGLE_uniformBuffer._ublockB)._ue[3]._um65[3], metal::float2x2(-1.0f, -9.0f, 7.0f, -6.0f));
  ANGLE_sbf2 *= ANGLE_sc38;
  float ANGLE_sc39 = _ucompare_mat2((*ANGLE_uniformBuffer._ublockB)._ue[3]._um65[4], metal::float2x2(5.0f, 5.0f, 7.0f, 8.0f));
  ANGLE_sbf2 *= ANGLE_sc39;
  float ANGLE_sc3a = _ucompare_mat2((*ANGLE_uniformBuffer._ublockB)._ue[3]._um65[5], metal::float2x2(-8.0f, 8.0f, -4.0f, 8.0f));
  ANGLE_sbf2 *= ANGLE_sc3a;
  float ANGLE_sc3b = _ucompare_mat2((*ANGLE_uniformBuffer._ublockB)._ue[3]._um65[6], metal::float2x2(-1.0f, 0.0f, -9.0f, 4.0f));
  ANGLE_sbf2 *= ANGLE_sc3b;
  float ANGLE_sc3c = _ucompare_mat2((*ANGLE_uniformBuffer._ublockB)._ue[3]._um65[7], metal::float2x2(3.0f, 3.0f, -3.0f, 3.0f));
  ANGLE_sbf2 *= ANGLE_sc3c;
  float ANGLE_sc3d = _ucompare_ivec2((*ANGLE_uniformBuffer._ublockB)._ue[3]._um66, metal::int2(4, 7));
  ANGLE_sbf2 *= ANGLE_sc3d;
  float ANGLE_sc3e = _ucompare_mat2((*ANGLE_uniformBuffer._ublockB)._ue[4]._um65[0], metal::float2x2(4.0f, -1.0f, 4.0f, -5.0f));
  ANGLE_sbf2 *= ANGLE_sc3e;
  float ANGLE_sc3f = _ucompare_mat2((*ANGLE_uniformBuffer._ublockB)._ue[4]._um65[1], metal::float2x2(-8.0f, -1.0f, 9.0f, -4.0f));
  ANGLE_sbf2 *= ANGLE_sc3f;
  float ANGLE_sc40 = _ucompare_mat2((*ANGLE_uniformBuffer._ublockB)._ue[4]._um65[2], metal::float2x2(-1.0f, -5.0f, 3.0f, -8.0f));
  ANGLE_sbf2 *= ANGLE_sc40;
  float ANGLE_sc41 = _ucompare_mat2((*ANGLE_uniformBuffer._ublockB)._ue[4]._um65[3], metal::float2x2(2.0f, -9.0f, -2.0f, 2.0f));
  ANGLE_sbf2 *= ANGLE_sc41;
  float ANGLE_sc42 = _ucompare_mat2((*ANGLE_uniformBuffer._ublockB)._ue[4]._um65[4], metal::float2x2(7.0f, -7.0f, 8.0f, 4.0f));
  ANGLE_sbf2 *= ANGLE_sc42;
  float ANGLE_sc43 = _ucompare_mat2((*ANGLE_uniformBuffer._ublockB)._ue[4]._um65[5], metal::float2x2(0.0f, 7.0f, 7.0f, -8.0f));
  ANGLE_sbf2 *= ANGLE_sc43;
  float ANGLE_sc44 = _ucompare_mat2((*ANGLE_uniformBuffer._ublockB)._ue[4]._um65[6], metal::float2x2(6.0f, 3.0f, -7.0f, 9.0f));
  ANGLE_sbf2 *= ANGLE_sc44;
  float ANGLE_sc45 = _ucompare_mat2((*ANGLE_uniformBuffer._ublockB)._ue[4]._um65[7], metal::float2x2(5.0f, 0.0f, -9.0f, 8.0f));
  ANGLE_sbf2 *= ANGLE_sc45;
  float ANGLE_sc46 = _ucompare_ivec2((*ANGLE_uniformBuffer._ublockB)._ue[4]._um66, metal::int2(0, 2));
  ANGLE_sbf2 *= ANGLE_sc46;
  float ANGLE_sc47 = _ucompare_mat2((*ANGLE_uniformBuffer._ublockB)._ue[5]._um65[0], metal::float2x2(2.0f, -3.0f, -7.0f, 8.0f));
  ANGLE_sbf2 *= ANGLE_sc47;
  float ANGLE_sc48 = _ucompare_mat2((*ANGLE_uniformBuffer._ublockB)._ue[5]._um65[1], metal::float2x2(-3.0f, 5.0f, -7.0f, -6.0f));
  ANGLE_sbf2 *= ANGLE_sc48;
  float ANGLE_sc49 = _ucompare_mat2((*ANGLE_uniformBuffer._ublockB)._ue[5]._um65[2], metal::float2x2(-9.0f, 3.0f, -5.0f, -8.0f));
  ANGLE_sbf2 *= ANGLE_sc49;
  float ANGLE_sc4a = _ucompare_mat2((*ANGLE_uniformBuffer._ublockB)._ue[5]._um65[3], metal::float2x2(3.0f, 0.0f, -2.0f, -4.0f));
  ANGLE_sbf2 *= ANGLE_sc4a;
  float ANGLE_sc4b = _ucompare_mat2((*ANGLE_uniformBuffer._ublockB)._ue[5]._um65[4], metal::float2x2(-4.0f, 5.0f, -6.0f, 1.0f));
  ANGLE_sbf2 *= ANGLE_sc4b;
  float ANGLE_sc4c = _ucompare_mat2((*ANGLE_uniformBuffer._ublockB)._ue[5]._um65[5], metal::float2x2(1.0f, 6.0f, -3.0f, 2.0f));
  ANGLE_sbf2 *= ANGLE_sc4c;
  float ANGLE_sc4d = _ucompare_mat2((*ANGLE_uniformBuffer._ublockB)._ue[5]._um65[6], metal::float2x2(-1.0f, 8.0f, -7.0f, -3.0f));
  ANGLE_sbf2 *= ANGLE_sc4d;
  float ANGLE_sc4e = _ucompare_mat2((*ANGLE_uniformBuffer._ublockB)._ue[5]._um65[7], metal::float2x2(8.0f, -7.0f, -9.0f, 7.0f));
  ANGLE_sbf2 *= ANGLE_sc4e;
  float ANGLE_sc4f = _ucompare_ivec2((*ANGLE_uniformBuffer._ublockB)._ue[5]._um66, metal::int2(9, 9));
  ANGLE_sbf2 *= ANGLE_sc4f;
  float ANGLE_sc50 = _ucompare_ivec2((*ANGLE_uniformBuffer.ANGLE__1)._uh, metal::int2(-3, -2));
  ANGLE_sbf2 *= ANGLE_sc50;
  float ANGLE_sc51 = _ucompare_ivec4((*ANGLE_uniformBuffer._ublockD)._ui, metal::int4(6, 7, 6, 1));
  ANGLE_sbf2 *= ANGLE_sc51;
  float ANGLE_sc52 = _ucompare_mat3x2((*ANGLE_uniformBuffer._ublockE)._ul[0], metal::float3x2(-7.0f, -7.0f, 7.0f, -1.0f, 1.0f, 7.0f));
  ANGLE_sbf2 *= ANGLE_sc52;
  float ANGLE_sc53 = _ucompare_mat3x2((*ANGLE_uniformBuffer._ublockE)._ul[1], metal::float3x2(0.0f, -5.0f, -9.0f, -1.0f, -2.0f, -4.0f));
  ANGLE_sbf2 *= ANGLE_sc53;
  float ANGLE_sc54 = _ucompare_mat3x2((*ANGLE_uniformBuffer._ublockE)._ul[2], metal::float3x2(-4.0f, 4.0f, -8.0f, -6.0f, 0.0f, 2.0f));
  ANGLE_sbf2 *= ANGLE_sc54;
  float ANGLE_sc55 = _ucompare_mat3x2((*ANGLE_uniformBuffer._ublockE)._ul[3], metal::float3x2(-3.0f, 8.0f, 9.0f, -5.0f, 8.0f, 7.0f));
  ANGLE_sbf2 *= ANGLE_sc55;
  float ANGLE_sc56 = _ucompare_mat3x2((*ANGLE_uniformBuffer._ublockE)._ul[4], metal::float3x2(1.0f, -5.0f, -1.0f, -5.0f, 2.0f, 7.0f));
  ANGLE_sbf2 *= ANGLE_sc56;
  float ANGLE_sc57 = _ucompare_mat3x2((*ANGLE_uniformBuffer._ublockE)._ul[5], metal::float3x2(1.0f, 8.0f, -6.0f, 3.0f, -4.0f, -3.0f));
  ANGLE_sbf2 *= ANGLE_sc57;
  ANGLE_vertexOut._uv_vtxResult = ANGLE_sbf2;
}

vertex __VERTEX_OUT(ANGLE_VertexOut)  main0(constant ANGLE_UniformBuffer & ANGLE_uniformBuffer [[buffer(24)]], ANGLE_VertexIn ANGLE_vertexIn [[stage_in]], constant ANGLEUniformBlock & ANGLE_angleUniforms [[buffer(17)]], uint32_t ANGLE_instanceIdMod [[instance_id]], uint32_t ANGLE_baseInstance [[base_instance]], uint32_t ANGLE_vertexIDMetal [[vertex_id]]  )
{
  ANGLE_VertexOut ANGLE_vertexOut;
  {
    ANGLE_vertexOut.gl_PointSize = 1.0f;
    ANGLE__0_main(ANGLE_uniformBuffer, ANGLE_vertexOut, ANGLE_vertexIn);
    
    float ANGLE_sc59;
    if (ANGLE_angleUniforms.ANGLE_depthRange.y < ANGLE_angleUniforms.ANGLE_depthRange.x)
    {
      ANGLE_sc59 = -1.0f;
    }
    else
    {
      ANGLE_sc59 = 1.0f;
    }
    ANGLE_vertexOut.gl_Position.z = (ANGLE_vertexOut.gl_Position.z * ANGLE_sc59);
    uint32_t ANGLE_sc5b = ANGLE_rshift(ANGLE_angleUniforms.ANGLE_misc, 20u);
    uint32_t ANGLE_sc5c = (ANGLE_sc5b & 1u);
    bool ANGLE_sc5d = bool(ANGLE_sc5c);
    if (ANGLE_sc5d)
    {
      float ANGLE_sc5e = (ANGLE_vertexOut.gl_Position.z + ANGLE_vertexOut.gl_Position.w);
      ANGLE_vertexOut.gl_Position.z = (ANGLE_sc5e * 0.5f);
    } else {}
    metal::float4 ANGLE_sc60 = metal::unpack_snorm4x8_to_float(ANGLE_angleUniforms.ANGLE_flipXY);
    ANGLE_vertexOut.gl_Position.y = (ANGLE_vertexOut.gl_Position.y * ANGLE_sc60.w);
    if (ANGLERasterizerDisabled)
    {
      ANGLE_vertexOut.gl_Position = ANGLE_sbfc(-3.0f, -3.0f, -3.0f, 1.0f);
    } else {}
  }
  #if TRANSFORM_FEEDBACK_ENABLED
  return;
  #else
  return ANGLE_vertexOut;
  #endif

}

