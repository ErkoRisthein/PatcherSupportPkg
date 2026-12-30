

#include <metal_stdlib>

#define ANGLE_ALWAYS_INLINE __attribute__((always_inline))

ANGLE_ALWAYS_INLINE int ANGLE_int_clamp(int value, int minValue, int maxValue)
{
    return ((value < minValue) ?  minValue : ((value > maxValue) ? maxValue : value));
};

#define ANGLE_RASTERIZATION_DISCARD_INDEX     0
#define ANGLE_MULTISAMPLED_RENDERING_INDEX    1
#define ANGLE_DEPTH_WRITE_ENABLED_INDEX       2

constant bool ANGLERasterizerDisabled       [[function_constant(ANGLE_RASTERIZATION_DISCARD_INDEX)]];
constant bool ANGLEMultisampledRendering    [[function_constant(ANGLE_MULTISAMPLED_RENDERING_INDEX)]];
constant bool ANGLEDepthWriteEnabled        [[function_constant(ANGLE_DEPTH_WRITE_ENABLED_INDEX)]];

#define ANGLE_ALPHA0 ANGLE_fragmentOut._udEQP_FragColor.a

constant bool ANGLESampleMaskWriteEnabled = ANGLEMultisampledRendering;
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

template <typename X, typename Y>
ANGLE_ALWAYS_INLINE X ANGLE_ilshift(X x, Y y)
{
    using UX = metal::make_unsigned_t<X>;
    return as_type<X>(UX(x) << (y & Y(31)));
}

template <typename X, typename Y, typename Z = metal::conditional_t<metal::is_scalar_v<Y>, X, Y>>
ANGLE_ALWAYS_INLINE Z ANGLE_subInt(X x, Y y)
{
    using U = metal::make_unsigned_t<Z>;
    return as_type<Z>(U(Z(x)) - U(Z(y)));
}

template <typename X, typename Y>
ANGLE_ALWAYS_INLINE X ANGLE_ftoi(Y y)
{
    Y min = Y(metal::numeric_limits<X>::min());
    Y max = Y(metal::numeric_limits<X>::max()) * Y(1.0f - 0x1.0p-24f);
    return X(metal::clamp(y, min, max));
}

template <typename X, typename Y, typename Z = metal::conditional_t<metal::is_scalar_v<Y>, X, Y>>
ANGLE_ALWAYS_INLINE Z ANGLE_addInt(X x, Y y)
{
    using U = metal::make_unsigned_t<Z>;
    return as_type<Z>(U(Z(x)) + U(Z(y)));
}

template <typename X, typename Y, typename Z = metal::conditional_t<metal::is_scalar_v<Y>, X, Y>>
ANGLE_ALWAYS_INLINE Z ANGLE_imul(X x, Y y)
{
    using U = metal::make_unsigned_t<Z>;
    return as_type<Z>(U(Z(x)) * U(Z(y)));
}

template <typename X, typename Y>
ANGLE_ALWAYS_INLINE X ANGLE_ulshift(X x, Y y)
{
    return x << (y & Y(31));
}

struct ANGLE_InvocationFragmentGlobals
{
  metal::float4 gl_FragCoord [[position]];
};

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

struct ANGLE_NonConstGlobals
{
  metal::float4 ANGLE_flippedFragCoord;
};

struct _bBlockF
{
  metal::int3 _um;
  metal::int4 _un;
  metal::uint2 _uo;
  metal::float2x3 _up;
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
  constant _bBlockF * ANGLE__2[[id(3)]];
};

struct ANGLE_FragmentOut
{
  metal::float4 _udEQP_FragColor [[color(0)]];
  uint32_t ANGLE_metal_SampleMask [[sample_mask, function_constant(ANGLESampleMaskWriteEnabled)]];
};

struct ANGLE_FragmentIn
{
  float _uv_vtxResult;
};

metal::float2 ANGLE_sc0e(float ANGLE_sc0f, float ANGLE_sc10)
{
  metal::float2 ANGLE_sc11 = metal::float2(ANGLE_sc0f, ANGLE_sc10);
  return ANGLE_sc11;;
}

metal::float2 ANGLE_sc0b(float ANGLE_sc0c, float ANGLE_sc0d)
{
  metal::float2 ANGLE_sc12 = metal::float2(ANGLE_sc0c, ANGLE_sc0d);
  return ANGLE_sc12;;
}

metal::float4 ANGLE_sc06(float ANGLE_sc07, float ANGLE_sc08, float ANGLE_sc09, float ANGLE_sc0a)
{
  metal::float4 ANGLE_sc13 = metal::float4(ANGLE_sc07, ANGLE_sc08, ANGLE_sc09, ANGLE_sc0a);
  return ANGLE_sc13;;
}

float _ucompare_float(float ANGLE_sbcc, float ANGLE_sbcd)
{
  float ANGLE_sc14 = (ANGLE_sbcc - ANGLE_sbcd);
  float ANGLE_sc15 = metal::abs(ANGLE_sc14);
  float ANGLE_sc17;
  if (ANGLE_sc15 < 0.0500000007f)
  {
    ANGLE_sc17 = 1.0f;
  }
  else
  {
    ANGLE_sc17 = 0.0f;
  }
  return ANGLE_sc17;;
}

float _ucompare_vec2(metal::float2 ANGLE_sbcf, metal::float2 ANGLE_sbd0)
{
  float ANGLE_sc18 = _ucompare_float(ANGLE_sbcf.x, ANGLE_sbd0.x);
  float ANGLE_sc19 = _ucompare_float(ANGLE_sbcf.y, ANGLE_sbd0.y);
  float ANGLE_sc1a = (ANGLE_sc18 * ANGLE_sc19);
  return ANGLE_sc1a;;
}

float _ucompare_vec3(metal::float3 ANGLE_sbd2, metal::float3 ANGLE_sbd3)
{
  float ANGLE_sc1b = _ucompare_float(ANGLE_sbd2.x, ANGLE_sbd3.x);
  float ANGLE_sc1c = _ucompare_float(ANGLE_sbd2.y, ANGLE_sbd3.y);
  float ANGLE_sc1d = (ANGLE_sc1b * ANGLE_sc1c);
  float ANGLE_sc1e = _ucompare_float(ANGLE_sbd2.z, ANGLE_sbd3.z);
  float ANGLE_sc1f = (ANGLE_sc1d * ANGLE_sc1e);
  return ANGLE_sc1f;;
}

float _ucompare_mat2(metal::float2x2 ANGLE_sbd5, metal::float2x2 ANGLE_sbd6)
{
  float ANGLE_sc20 = _ucompare_vec2(ANGLE_sbd5[0], ANGLE_sbd6[0]);
  float ANGLE_sc21 = _ucompare_vec2(ANGLE_sbd5[1], ANGLE_sbd6[1]);
  float ANGLE_sc22 = (ANGLE_sc20 * ANGLE_sc21);
  return ANGLE_sc22;;
}

float _ucompare_mat2x3(metal::float2x3 ANGLE_sbd8, metal::float2x3 ANGLE_sbd9)
{
  float ANGLE_sc23 = _ucompare_vec3(ANGLE_sbd8[0], ANGLE_sbd9[0]);
  float ANGLE_sc24 = _ucompare_vec3(ANGLE_sbd8[1], ANGLE_sbd9[1]);
  float ANGLE_sc25 = (ANGLE_sc23 * ANGLE_sc24);
  return ANGLE_sc25;;
}

float _ucompare_mat3(metal::float3x3 ANGLE_sbde, metal::float3x3 ANGLE_sbdf)
{
  float ANGLE_sc26 = _ucompare_vec3(ANGLE_sbde[0], ANGLE_sbdf[0]);
  float ANGLE_sc27 = _ucompare_vec3(ANGLE_sbde[1], ANGLE_sbdf[1]);
  float ANGLE_sc28 = (ANGLE_sc26 * ANGLE_sc27);
  float ANGLE_sc29 = _ucompare_vec3(ANGLE_sbde[2], ANGLE_sbdf[2]);
  float ANGLE_sc2a = (ANGLE_sc28 * ANGLE_sc29);
  return ANGLE_sc2a;;
}

float _ucompare_ivec2(metal::int2 ANGLE_sbe1, metal::int2 ANGLE_sbe2)
{
  float ANGLE_sc2c;
  if (ANGLE_equal(ANGLE_sbe1, ANGLE_sbe2))
  {
    ANGLE_sc2c = 1.0f;
  }
  else
  {
    ANGLE_sc2c = 0.0f;
  }
  return ANGLE_sc2c;;
}

float _ucompare_ivec3(metal::int3 ANGLE_sbe4, metal::int3 ANGLE_sbe5)
{
  float ANGLE_sc2e;
  if (ANGLE_equal(ANGLE_sbe4, ANGLE_sbe5))
  {
    ANGLE_sc2e = 1.0f;
  }
  else
  {
    ANGLE_sc2e = 0.0f;
  }
  return ANGLE_sc2e;;
}

float _ucompare_ivec4(metal::int4 ANGLE_sbe7, metal::int4 ANGLE_sbe8)
{
  float ANGLE_sc30;
  if (ANGLE_equal(ANGLE_sbe7, ANGLE_sbe8))
  {
    ANGLE_sc30 = 1.0f;
  }
  else
  {
    ANGLE_sc30 = 0.0f;
  }
  return ANGLE_sc30;;
}

float _ucompare_uvec2(metal::uint2 ANGLE_sbea, metal::uint2 ANGLE_sbeb)
{
  float ANGLE_sc32;
  if (ANGLE_equal(ANGLE_sbea, ANGLE_sbeb))
  {
    ANGLE_sc32 = 1.0f;
  }
  else
  {
    ANGLE_sc32 = 0.0f;
  }
  return ANGLE_sc32;;
}

float _ucompare_uvec3(metal::uint3 ANGLE_sbed, metal::uint3 ANGLE_sbee)
{
  float ANGLE_sc34;
  if (ANGLE_equal(ANGLE_sbed, ANGLE_sbee))
  {
    ANGLE_sc34 = 1.0f;
  }
  else
  {
    ANGLE_sc34 = 0.0f;
  }
  return ANGLE_sc34;;
}

float _ucompare_bvec4(metal::bool4 ANGLE_sbf3, metal::bool4 ANGLE_sbf4)
{
  float ANGLE_sc36;
  if (ANGLE_equal(ANGLE_sbf3, ANGLE_sbf4))
  {
    ANGLE_sc36 = 1.0f;
  }
  else
  {
    ANGLE_sc36 = 0.0f;
  }
  return ANGLE_sc36;;
}

void ANGLE__0_main(constant ANGLE_UniformBuffer & ANGLE_uniformBuffer, thread ANGLE_FragmentOut & ANGLE_fragmentOut, thread ANGLE_FragmentIn & ANGLE_fragmentIn)
{
  ANGLE_fragmentOut._udEQP_FragColor = metal::float4(0.0f, 0.0f, 0.0f, 0.0f);
  float ANGLE_sbf6 = 1.0f;
  float ANGLE_sc37 = _ucompare_ivec2((*ANGLE_uniformBuffer._ublockB)._ua, metal::int2(-1, 7));
  ANGLE_sbf6 *= ANGLE_sc37;
  float ANGLE_sc38 = _ucompare_vec2((*ANGLE_uniformBuffer._ublockB)._ub, metal::float2(-1.0f, 1.0f));
  ANGLE_sbf6 *= ANGLE_sc38;
  float ANGLE_sc39 = _ucompare_ivec4((*ANGLE_uniformBuffer._ublockB)._uc[0], metal::int4(-4, 8, 4, -1));
  ANGLE_sbf6 *= ANGLE_sc39;
  float ANGLE_sc3a = _ucompare_ivec4((*ANGLE_uniformBuffer._ublockB)._uc[1], metal::int4(9, 5, 4, -5));
  ANGLE_sbf6 *= ANGLE_sc3a;
  float ANGLE_sc3b = _ucompare_ivec4((*ANGLE_uniformBuffer._ublockB)._uc[2], metal::int4(-7, 2, 2, -6));
  ANGLE_sbf6 *= ANGLE_sc3b;
  float ANGLE_sc3c = _ucompare_uvec3((*ANGLE_uniformBuffer._ublockB)._ud, metal::uint3(4u, 8u, 1u));
  ANGLE_sbf6 *= ANGLE_sc3c;
  float ANGLE_sc3d = _ucompare_mat2((*ANGLE_uniformBuffer._ublockB)._ue[0]._um65[0], metal::float2x2(-4.0f, 8.0f, -5.0f, -6.0f));
  ANGLE_sbf6 *= ANGLE_sc3d;
  float ANGLE_sc3e = _ucompare_mat2((*ANGLE_uniformBuffer._ublockB)._ue[0]._um65[1], metal::float2x2(2.0f, -5.0f, 4.0f, 7.0f));
  ANGLE_sbf6 *= ANGLE_sc3e;
  float ANGLE_sc3f = _ucompare_mat2((*ANGLE_uniformBuffer._ublockB)._ue[0]._um65[2], metal::float2x2(7.0f, -1.0f, -1.0f, 3.0f));
  ANGLE_sbf6 *= ANGLE_sc3f;
  float ANGLE_sc40 = _ucompare_mat2((*ANGLE_uniformBuffer._ublockB)._ue[0]._um65[3], metal::float2x2(0.0f, 8.0f, -3.0f, 9.0f));
  ANGLE_sbf6 *= ANGLE_sc40;
  float ANGLE_sc41 = _ucompare_mat2((*ANGLE_uniformBuffer._ublockB)._ue[0]._um65[4], metal::float2x2(0.0f, -5.0f, 6.0f, 5.0f));
  ANGLE_sbf6 *= ANGLE_sc41;
  float ANGLE_sc42 = _ucompare_mat2((*ANGLE_uniformBuffer._ublockB)._ue[0]._um65[5], metal::float2x2(9.0f, 0.0f, -3.0f, -7.0f));
  ANGLE_sbf6 *= ANGLE_sc42;
  float ANGLE_sc43 = _ucompare_mat2((*ANGLE_uniformBuffer._ublockB)._ue[0]._um65[6], metal::float2x2(7.0f, 0.0f, 4.0f, 3.0f));
  ANGLE_sbf6 *= ANGLE_sc43;
  float ANGLE_sc44 = _ucompare_mat2((*ANGLE_uniformBuffer._ublockB)._ue[0]._um65[7], metal::float2x2(-6.0f, 4.0f, -3.0f, -1.0f));
  ANGLE_sbf6 *= ANGLE_sc44;
  float ANGLE_sc45 = _ucompare_ivec2((*ANGLE_uniformBuffer._ublockB)._ue[0]._um66, metal::int2(4, 3));
  ANGLE_sbf6 *= ANGLE_sc45;
  float ANGLE_sc46 = _ucompare_mat2((*ANGLE_uniformBuffer._ublockB)._ue[1]._um65[0], metal::float2x2(-4.0f, 0.0f, 5.0f, 8.0f));
  ANGLE_sbf6 *= ANGLE_sc46;
  float ANGLE_sc47 = _ucompare_mat2((*ANGLE_uniformBuffer._ublockB)._ue[1]._um65[1], metal::float2x2(9.0f, -9.0f, 8.0f, 7.0f));
  ANGLE_sbf6 *= ANGLE_sc47;
  float ANGLE_sc48 = _ucompare_mat2((*ANGLE_uniformBuffer._ublockB)._ue[1]._um65[2], metal::float2x2(-7.0f, 4.0f, -2.0f, 6.0f));
  ANGLE_sbf6 *= ANGLE_sc48;
  float ANGLE_sc49 = _ucompare_mat2((*ANGLE_uniformBuffer._ublockB)._ue[1]._um65[3], metal::float2x2(-3.0f, -7.0f, -6.0f, 5.0f));
  ANGLE_sbf6 *= ANGLE_sc49;
  float ANGLE_sc4a = _ucompare_mat2((*ANGLE_uniformBuffer._ublockB)._ue[1]._um65[4], metal::float2x2(2.0f, -9.0f, 2.0f, 4.0f));
  ANGLE_sbf6 *= ANGLE_sc4a;
  float ANGLE_sc4b = _ucompare_mat2((*ANGLE_uniformBuffer._ublockB)._ue[1]._um65[5], metal::float2x2(6.0f, 2.0f, 5.0f, -7.0f));
  ANGLE_sbf6 *= ANGLE_sc4b;
  float ANGLE_sc4c = _ucompare_mat2((*ANGLE_uniformBuffer._ublockB)._ue[1]._um65[6], metal::float2x2(-1.0f, 5.0f, 8.0f, -6.0f));
  ANGLE_sbf6 *= ANGLE_sc4c;
  float ANGLE_sc4d = _ucompare_mat2((*ANGLE_uniformBuffer._ublockB)._ue[1]._um65[7], metal::float2x2(-4.0f, 8.0f, 6.0f, -1.0f));
  ANGLE_sbf6 *= ANGLE_sc4d;
  float ANGLE_sc4e = _ucompare_ivec2((*ANGLE_uniformBuffer._ublockB)._ue[1]._um66, metal::int2(5, 0));
  ANGLE_sbf6 *= ANGLE_sc4e;
  float ANGLE_sc4f = _ucompare_mat2((*ANGLE_uniformBuffer._ublockB)._ue[2]._um65[0], metal::float2x2(6.0f, 2.0f, 3.0f, -4.0f));
  ANGLE_sbf6 *= ANGLE_sc4f;
  float ANGLE_sc50 = _ucompare_mat2((*ANGLE_uniformBuffer._ublockB)._ue[2]._um65[1], metal::float2x2(9.0f, -3.0f, -5.0f, -2.0f));
  ANGLE_sbf6 *= ANGLE_sc50;
  float ANGLE_sc51 = _ucompare_mat2((*ANGLE_uniformBuffer._ublockB)._ue[2]._um65[2], metal::float2x2(-1.0f, -6.0f, 2.0f, -8.0f));
  ANGLE_sbf6 *= ANGLE_sc51;
  float ANGLE_sc52 = _ucompare_mat2((*ANGLE_uniformBuffer._ublockB)._ue[2]._um65[3], metal::float2x2(-6.0f, 0.0f, 1.0f, 3.0f));
  ANGLE_sbf6 *= ANGLE_sc52;
  float ANGLE_sc53 = _ucompare_mat2((*ANGLE_uniformBuffer._ublockB)._ue[2]._um65[4], metal::float2x2(-8.0f, -4.0f, 5.0f, -2.0f));
  ANGLE_sbf6 *= ANGLE_sc53;
  float ANGLE_sc54 = _ucompare_mat2((*ANGLE_uniformBuffer._ublockB)._ue[2]._um65[5], metal::float2x2(0.0f, -2.0f, -8.0f, 2.0f));
  ANGLE_sbf6 *= ANGLE_sc54;
  float ANGLE_sc55 = _ucompare_mat2((*ANGLE_uniformBuffer._ublockB)._ue[2]._um65[6], metal::float2x2(4.0f, 4.0f, 6.0f, -7.0f));
  ANGLE_sbf6 *= ANGLE_sc55;
  float ANGLE_sc56 = _ucompare_mat2((*ANGLE_uniformBuffer._ublockB)._ue[2]._um65[7], metal::float2x2(0.0f, -3.0f, 7.0f, -1.0f));
  ANGLE_sbf6 *= ANGLE_sc56;
  float ANGLE_sc57 = _ucompare_ivec2((*ANGLE_uniformBuffer._ublockB)._ue[2]._um66, metal::int2(8, 9));
  ANGLE_sbf6 *= ANGLE_sc57;
  float ANGLE_sc58 = _ucompare_mat2((*ANGLE_uniformBuffer._ublockB)._ue[3]._um65[0], metal::float2x2(8.0f, 9.0f, 0.0f, 5.0f));
  ANGLE_sbf6 *= ANGLE_sc58;
  float ANGLE_sc59 = _ucompare_mat2((*ANGLE_uniformBuffer._ublockB)._ue[3]._um65[1], metal::float2x2(3.0f, 1.0f, -4.0f, 1.0f));
  ANGLE_sbf6 *= ANGLE_sc59;
  float ANGLE_sc5a = _ucompare_mat2((*ANGLE_uniformBuffer._ublockB)._ue[3]._um65[2], metal::float2x2(-8.0f, -6.0f, 0.0f, 2.0f));
  ANGLE_sbf6 *= ANGLE_sc5a;
  float ANGLE_sc5b = _ucompare_mat2((*ANGLE_uniformBuffer._ublockB)._ue[3]._um65[3], metal::float2x2(-1.0f, -9.0f, 7.0f, -6.0f));
  ANGLE_sbf6 *= ANGLE_sc5b;
  float ANGLE_sc5c = _ucompare_mat2((*ANGLE_uniformBuffer._ublockB)._ue[3]._um65[4], metal::float2x2(5.0f, 5.0f, 7.0f, 8.0f));
  ANGLE_sbf6 *= ANGLE_sc5c;
  float ANGLE_sc5d = _ucompare_mat2((*ANGLE_uniformBuffer._ublockB)._ue[3]._um65[5], metal::float2x2(-8.0f, 8.0f, -4.0f, 8.0f));
  ANGLE_sbf6 *= ANGLE_sc5d;
  float ANGLE_sc5e = _ucompare_mat2((*ANGLE_uniformBuffer._ublockB)._ue[3]._um65[6], metal::float2x2(-1.0f, 0.0f, -9.0f, 4.0f));
  ANGLE_sbf6 *= ANGLE_sc5e;
  float ANGLE_sc5f = _ucompare_mat2((*ANGLE_uniformBuffer._ublockB)._ue[3]._um65[7], metal::float2x2(3.0f, 3.0f, -3.0f, 3.0f));
  ANGLE_sbf6 *= ANGLE_sc5f;
  float ANGLE_sc60 = _ucompare_ivec2((*ANGLE_uniformBuffer._ublockB)._ue[3]._um66, metal::int2(4, 7));
  ANGLE_sbf6 *= ANGLE_sc60;
  float ANGLE_sc61 = _ucompare_mat2((*ANGLE_uniformBuffer._ublockB)._ue[4]._um65[0], metal::float2x2(4.0f, -1.0f, 4.0f, -5.0f));
  ANGLE_sbf6 *= ANGLE_sc61;
  float ANGLE_sc62 = _ucompare_mat2((*ANGLE_uniformBuffer._ublockB)._ue[4]._um65[1], metal::float2x2(-8.0f, -1.0f, 9.0f, -4.0f));
  ANGLE_sbf6 *= ANGLE_sc62;
  float ANGLE_sc63 = _ucompare_mat2((*ANGLE_uniformBuffer._ublockB)._ue[4]._um65[2], metal::float2x2(-1.0f, -5.0f, 3.0f, -8.0f));
  ANGLE_sbf6 *= ANGLE_sc63;
  float ANGLE_sc64 = _ucompare_mat2((*ANGLE_uniformBuffer._ublockB)._ue[4]._um65[3], metal::float2x2(2.0f, -9.0f, -2.0f, 2.0f));
  ANGLE_sbf6 *= ANGLE_sc64;
  float ANGLE_sc65 = _ucompare_mat2((*ANGLE_uniformBuffer._ublockB)._ue[4]._um65[4], metal::float2x2(7.0f, -7.0f, 8.0f, 4.0f));
  ANGLE_sbf6 *= ANGLE_sc65;
  float ANGLE_sc66 = _ucompare_mat2((*ANGLE_uniformBuffer._ublockB)._ue[4]._um65[5], metal::float2x2(0.0f, 7.0f, 7.0f, -8.0f));
  ANGLE_sbf6 *= ANGLE_sc66;
  float ANGLE_sc67 = _ucompare_mat2((*ANGLE_uniformBuffer._ublockB)._ue[4]._um65[6], metal::float2x2(6.0f, 3.0f, -7.0f, 9.0f));
  ANGLE_sbf6 *= ANGLE_sc67;
  float ANGLE_sc68 = _ucompare_mat2((*ANGLE_uniformBuffer._ublockB)._ue[4]._um65[7], metal::float2x2(5.0f, 0.0f, -9.0f, 8.0f));
  ANGLE_sbf6 *= ANGLE_sc68;
  float ANGLE_sc69 = _ucompare_ivec2((*ANGLE_uniformBuffer._ublockB)._ue[4]._um66, metal::int2(0, 2));
  ANGLE_sbf6 *= ANGLE_sc69;
  float ANGLE_sc6a = _ucompare_mat2((*ANGLE_uniformBuffer._ublockB)._ue[5]._um65[0], metal::float2x2(2.0f, -3.0f, -7.0f, 8.0f));
  ANGLE_sbf6 *= ANGLE_sc6a;
  float ANGLE_sc6b = _ucompare_mat2((*ANGLE_uniformBuffer._ublockB)._ue[5]._um65[1], metal::float2x2(-3.0f, 5.0f, -7.0f, -6.0f));
  ANGLE_sbf6 *= ANGLE_sc6b;
  float ANGLE_sc6c = _ucompare_mat2((*ANGLE_uniformBuffer._ublockB)._ue[5]._um65[2], metal::float2x2(-9.0f, 3.0f, -5.0f, -8.0f));
  ANGLE_sbf6 *= ANGLE_sc6c;
  float ANGLE_sc6d = _ucompare_mat2((*ANGLE_uniformBuffer._ublockB)._ue[5]._um65[3], metal::float2x2(3.0f, 0.0f, -2.0f, -4.0f));
  ANGLE_sbf6 *= ANGLE_sc6d;
  float ANGLE_sc6e = _ucompare_mat2((*ANGLE_uniformBuffer._ublockB)._ue[5]._um65[4], metal::float2x2(-4.0f, 5.0f, -6.0f, 1.0f));
  ANGLE_sbf6 *= ANGLE_sc6e;
  float ANGLE_sc6f = _ucompare_mat2((*ANGLE_uniformBuffer._ublockB)._ue[5]._um65[5], metal::float2x2(1.0f, 6.0f, -3.0f, 2.0f));
  ANGLE_sbf6 *= ANGLE_sc6f;
  float ANGLE_sc70 = _ucompare_mat2((*ANGLE_uniformBuffer._ublockB)._ue[5]._um65[6], metal::float2x2(-1.0f, 8.0f, -7.0f, -3.0f));
  ANGLE_sbf6 *= ANGLE_sc70;
  float ANGLE_sc71 = _ucompare_mat2((*ANGLE_uniformBuffer._ublockB)._ue[5]._um65[7], metal::float2x2(8.0f, -7.0f, -9.0f, 7.0f));
  ANGLE_sbf6 *= ANGLE_sc71;
  float ANGLE_sc72 = _ucompare_ivec2((*ANGLE_uniformBuffer._ublockB)._ue[5]._um66, metal::int2(9, 9));
  ANGLE_sbf6 *= ANGLE_sc72;
  float ANGLE_sc73 = _ucompare_bvec4((*ANGLE_uniformBuffer.ANGLE__1)._uf, metal::bool4(false, false, true, false));
  ANGLE_sbf6 *= ANGLE_sc73;
  float ANGLE_sc74 = _ucompare_mat3((*ANGLE_uniformBuffer.ANGLE__1)._ug, metal::float3x3(0.0f, 7.0f, 7.0f, 3.0f, -2.0f, 9.0f, -7.0f, 0.0f, 6.0f));
  ANGLE_sbf6 *= ANGLE_sc74;
  float ANGLE_sc75 = _ucompare_ivec2((*ANGLE_uniformBuffer.ANGLE__1)._uh, metal::int2(-3, -2));
  ANGLE_sbf6 *= ANGLE_sc75;
  float ANGLE_sc76 = _ucompare_uvec3((*ANGLE_uniformBuffer._ublockD)._uj, metal::uint3(8u, 4u, 9u));
  ANGLE_sbf6 *= ANGLE_sc76;
  float ANGLE_sc77 = _ucompare_ivec3((*ANGLE_uniformBuffer.ANGLE__2)._um, metal::int3(4, -9, 4));
  ANGLE_sbf6 *= ANGLE_sc77;
  float ANGLE_sc78 = _ucompare_ivec4((*ANGLE_uniformBuffer.ANGLE__2)._un, metal::int4(8, -8, -5, 5));
  ANGLE_sbf6 *= ANGLE_sc78;
  float ANGLE_sc79 = _ucompare_uvec2((*ANGLE_uniformBuffer.ANGLE__2)._uo, metal::uint2(2u, 9u));
  ANGLE_sbf6 *= ANGLE_sc79;
  float ANGLE_sc7a = _ucompare_mat2x3((*ANGLE_uniformBuffer.ANGLE__2)._up, metal::float2x3(3.0f, -9.0f, 9.0f, -4.0f, -6.0f, -1.0f));
  ANGLE_sbf6 *= ANGLE_sc7a;
  ANGLE_fragmentOut._udEQP_FragColor = ANGLE_sc06(1.0f, ANGLE_fragmentIn._uv_vtxResult, ANGLE_sbf6, 1.0f);
}

fragment ANGLE_FragmentOut main0(constant ANGLE_UniformBuffer & ANGLE_uniformBuffer [[buffer(24)]], ANGLE_FragmentIn ANGLE_fragmentIn [[stage_in]], constant ANGLEUniformBlock & ANGLE_angleUniforms [[buffer(17)]], metal::float4 gl_FragCoord [[position]])
{
  ANGLE_InvocationFragmentGlobals ANGLE_invocationFragmentGlobals;
  ANGLE_invocationFragmentGlobals.gl_FragCoord = gl_FragCoord;
  {
    ANGLE_FragmentOut ANGLE_fragmentOut;
    {
      ANGLE_NonConstGlobals ANGLE_nonConstGlobals;
      {
        ANGLE_nonConstGlobals.ANGLE_flippedFragCoord = ANGLE_invocationFragmentGlobals.gl_FragCoord;
        uint32_t ANGLE_sc7c = (ANGLE_angleUniforms.ANGLE_renderArea & 65535u);
        float ANGLE_sc7d = float(ANGLE_sc7c);
        uint32_t ANGLE_sc7e = ANGLE_rshift(ANGLE_angleUniforms.ANGLE_renderArea, 16u);
        float ANGLE_sc7f = float(ANGLE_sc7e);
        metal::float2 ANGLE_sc80 = ANGLE_sc0b(ANGLE_sc7d, ANGLE_sc7f);
        metal::float2 ANGLE_sc81 = (ANGLE_sc80 * 0.5f);
        metal::float2 ANGLE_sc82 = (ANGLE_invocationFragmentGlobals.gl_FragCoord.xy - ANGLE_sc81);
        metal::float4 ANGLE_sc83 = metal::unpack_snorm4x8_to_float(ANGLE_angleUniforms.ANGLE_flipXY);
        metal::float2 ANGLE_sc84 = (ANGLE_sc82 * ANGLE_sc83.xy);
        uint32_t ANGLE_sc85 = (ANGLE_angleUniforms.ANGLE_renderArea & 65535u);
        float ANGLE_sc86 = float(ANGLE_sc85);
        uint32_t ANGLE_sc87 = ANGLE_rshift(ANGLE_angleUniforms.ANGLE_renderArea, 16u);
        float ANGLE_sc88 = float(ANGLE_sc87);
        metal::float2 ANGLE_sc89 = ANGLE_sc0e(ANGLE_sc86, ANGLE_sc88);
        metal::float2 ANGLE_sc8a = (ANGLE_sc89 * 0.5f);
        ANGLE_nonConstGlobals.ANGLE_flippedFragCoord.xy = (ANGLE_sc84 + ANGLE_sc8a);
        ANGLE__0_main(ANGLE_uniformBuffer, ANGLE_fragmentOut, ANGLE_fragmentIn);
        if (ANGLEMultisampledRendering)
        {
          ANGLE_fragmentOut.ANGLE_metal_SampleMask = ANGLE_angleUniforms.ANGLE_coverageMask;
          uint32_t ANGLE_sc8c = ANGLE_rshift(ANGLE_angleUniforms.ANGLE_misc, 21u);
          uint32_t ANGLE_sc8d = (ANGLE_sc8c & 1u);
          bool ANGLE_sc8e = bool(ANGLE_sc8d);
          if (ANGLE_sc8e)
          {
            int ANGLE_sc00 = gl_FragCoord.x;
            int ANGLE_sc01 = gl_FragCoord.y;
            ANGLE_sc00 = ANGLE_ilshift(ANGLE_sc00, 1);
            ANGLE_sc01 &= 1;
            ANGLE_sc00 = ANGLE_subInt(ANGLE_sc00, ANGLE_sc01);
            ANGLE_sc00 &= 3;
            float ANGLE_sc03 = metal::saturate(ANGLE_ALPHA0);
            ANGLE_sc03 *= 510.0f;
            int ANGLE_sc04 = ANGLE_ftoi<int>(ANGLE_sc03);
            uint32_t ANGLE_sc91 = metal::get_num_samples();
            switch (ANGLE_sc91)
            {
              case 2:
                ANGLE_sc00 = ANGLE_ilshift(ANGLE_sc00, 6);
                ANGLE_sc04 = ANGLE_addInt(ANGLE_sc04, 225);
                ANGLE_sc04 = ANGLE_subInt(ANGLE_sc04, ANGLE_sc00);
                ANGLE_sc04 = ANGLE_rshift(ANGLE_sc04, 8);
                ANGLE_sc04 = ANGLE_imul(ANGLE_sc04, 3);
                ANGLE_sc04 = ANGLE_rshift(ANGLE_sc04, 1);
                break;
              case 4:
                ANGLE_sc00 = ANGLE_ilshift(ANGLE_sc00, 5);
                ANGLE_sc04 = ANGLE_addInt(ANGLE_sc04, 113);
                ANGLE_sc04 = ANGLE_subInt(ANGLE_sc04, ANGLE_sc00);
                ANGLE_sc04 = ANGLE_rshift(ANGLE_sc04, 7);
                ANGLE_sc04 = ANGLE_ilshift(ANGLE_sc04, 2);
                ANGLE_sc04 = ANGLE_rshift(1030416, ANGLE_sc04);
                break;
              case 8:
                ANGLE_sc00 = ANGLE_ilshift(ANGLE_sc00, 4);
                ANGLE_sc04 = ANGLE_addInt(ANGLE_sc04, 57);
                ANGLE_sc04 = ANGLE_subInt(ANGLE_sc04, ANGLE_sc00);
                ANGLE_sc04 = ANGLE_rshift(ANGLE_sc04, 6);
                ANGLE_sc04 = ANGLE_ulshift(4294967295u, ANGLE_sc04);
                ANGLE_sc04 = (~ANGLE_sc04);
                break;
            }
            ANGLE_fragmentOut.ANGLE_metal_SampleMask &= ANGLE_sc04;
          } else {}
        } else {}
      }
    }
    return ANGLE_fragmentOut;;
  }
}

