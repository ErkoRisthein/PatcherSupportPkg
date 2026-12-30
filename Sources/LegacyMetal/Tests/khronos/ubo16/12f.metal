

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
  metal::float4x3 _uo;
  metal::uint3 _up;
  metal::float2x2 _uq;
  metal::float3x3 _ur;
  metal::float4 _us;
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
  constant _bBlockF * ANGLE__3[[id(2)]];
  metal::array<constant _bBlockC *, 3> _ublockC[[id(3)]];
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

metal::float2 ANGLE_sc15(float ANGLE_sc16, float ANGLE_sc17)
{
  metal::float2 ANGLE_sc18 = metal::float2(ANGLE_sc16, ANGLE_sc17);
  return ANGLE_sc18;;
}

metal::float2 ANGLE_sc12(float ANGLE_sc13, float ANGLE_sc14)
{
  metal::float2 ANGLE_sc19 = metal::float2(ANGLE_sc13, ANGLE_sc14);
  return ANGLE_sc19;;
}

metal::float4 ANGLE_sc0d(float ANGLE_sc0e, float ANGLE_sc0f, float ANGLE_sc10, float ANGLE_sc11)
{
  metal::float4 ANGLE_sc1a = metal::float4(ANGLE_sc0e, ANGLE_sc0f, ANGLE_sc10, ANGLE_sc11);
  return ANGLE_sc1a;;
}

float _ucompare_float(float ANGLE_sbd0, float ANGLE_sbd1)
{
  float ANGLE_sc1b = (ANGLE_sbd0 - ANGLE_sbd1);
  float ANGLE_sc1c = metal::abs(ANGLE_sc1b);
  float ANGLE_sc1e;
  if (ANGLE_sc1c < 0.0500000007f)
  {
    ANGLE_sc1e = 1.0f;
  }
  else
  {
    ANGLE_sc1e = 0.0f;
  }
  return ANGLE_sc1e;;
}

float _ucompare_vec2(metal::float2 ANGLE_sbd3, metal::float2 ANGLE_sbd4)
{
  float ANGLE_sc1f = _ucompare_float(ANGLE_sbd3.x, ANGLE_sbd4.x);
  float ANGLE_sc20 = _ucompare_float(ANGLE_sbd3.y, ANGLE_sbd4.y);
  float ANGLE_sc21 = (ANGLE_sc1f * ANGLE_sc20);
  return ANGLE_sc21;;
}

float _ucompare_vec3(metal::float3 ANGLE_sbd6, metal::float3 ANGLE_sbd7)
{
  float ANGLE_sc22 = _ucompare_float(ANGLE_sbd6.x, ANGLE_sbd7.x);
  float ANGLE_sc23 = _ucompare_float(ANGLE_sbd6.y, ANGLE_sbd7.y);
  float ANGLE_sc24 = (ANGLE_sc22 * ANGLE_sc23);
  float ANGLE_sc25 = _ucompare_float(ANGLE_sbd6.z, ANGLE_sbd7.z);
  float ANGLE_sc26 = (ANGLE_sc24 * ANGLE_sc25);
  return ANGLE_sc26;;
}

float _ucompare_vec4(metal::float4 ANGLE_sbd9, metal::float4 ANGLE_sbda)
{
  float ANGLE_sc27 = _ucompare_float(ANGLE_sbd9.x, ANGLE_sbda.x);
  float ANGLE_sc28 = _ucompare_float(ANGLE_sbd9.y, ANGLE_sbda.y);
  float ANGLE_sc29 = (ANGLE_sc27 * ANGLE_sc28);
  float ANGLE_sc2a = _ucompare_float(ANGLE_sbd9.z, ANGLE_sbda.z);
  float ANGLE_sc2b = (ANGLE_sc29 * ANGLE_sc2a);
  float ANGLE_sc2c = _ucompare_float(ANGLE_sbd9.w, ANGLE_sbda.w);
  float ANGLE_sc2d = (ANGLE_sc2b * ANGLE_sc2c);
  return ANGLE_sc2d;;
}

float _ucompare_mat2(metal::float2x2 ANGLE_sbdc, metal::float2x2 ANGLE_sbdd)
{
  float ANGLE_sc2e = _ucompare_vec2(ANGLE_sbdc[0], ANGLE_sbdd[0]);
  float ANGLE_sc2f = _ucompare_vec2(ANGLE_sbdc[1], ANGLE_sbdd[1]);
  float ANGLE_sc30 = (ANGLE_sc2e * ANGLE_sc2f);
  return ANGLE_sc30;;
}

float _ucompare_mat4x3(metal::float4x3 ANGLE_sbe2, metal::float4x3 ANGLE_sbe3)
{
  float ANGLE_sc31 = _ucompare_vec3(ANGLE_sbe2[0], ANGLE_sbe3[0]);
  float ANGLE_sc32 = _ucompare_vec3(ANGLE_sbe2[1], ANGLE_sbe3[1]);
  float ANGLE_sc33 = (ANGLE_sc31 * ANGLE_sc32);
  float ANGLE_sc34 = _ucompare_vec3(ANGLE_sbe2[2], ANGLE_sbe3[2]);
  float ANGLE_sc35 = (ANGLE_sc33 * ANGLE_sc34);
  float ANGLE_sc36 = _ucompare_vec3(ANGLE_sbe2[3], ANGLE_sbe3[3]);
  float ANGLE_sc37 = (ANGLE_sc35 * ANGLE_sc36);
  return ANGLE_sc37;;
}

float _ucompare_mat4(metal::float4x4 ANGLE_sbe5, metal::float4x4 ANGLE_sbe6)
{
  float ANGLE_sc38 = _ucompare_vec4(ANGLE_sbe5[0], ANGLE_sbe6[0]);
  float ANGLE_sc39 = _ucompare_vec4(ANGLE_sbe5[1], ANGLE_sbe6[1]);
  float ANGLE_sc3a = (ANGLE_sc38 * ANGLE_sc39);
  float ANGLE_sc3b = _ucompare_vec4(ANGLE_sbe5[2], ANGLE_sbe6[2]);
  float ANGLE_sc3c = (ANGLE_sc3a * ANGLE_sc3b);
  float ANGLE_sc3d = _ucompare_vec4(ANGLE_sbe5[3], ANGLE_sbe6[3]);
  float ANGLE_sc3e = (ANGLE_sc3c * ANGLE_sc3d);
  return ANGLE_sc3e;;
}

float _ucompare_int(int ANGLE_sbe8, int ANGLE_sbe9)
{
  float ANGLE_sc40;
  if (ANGLE_sbe8 == ANGLE_sbe9)
  {
    ANGLE_sc40 = 1.0f;
  }
  else
  {
    ANGLE_sc40 = 0.0f;
  }
  return ANGLE_sc40;;
}

float _ucompare_ivec3(metal::int3 ANGLE_sbeb, metal::int3 ANGLE_sbec)
{
  float ANGLE_sc42;
  if (ANGLE_equal(ANGLE_sbeb, ANGLE_sbec))
  {
    ANGLE_sc42 = 1.0f;
  }
  else
  {
    ANGLE_sc42 = 0.0f;
  }
  return ANGLE_sc42;;
}

float _ucompare_uvec3(metal::uint3 ANGLE_sbf1, metal::uint3 ANGLE_sbf2)
{
  float ANGLE_sc44;
  if (ANGLE_equal(ANGLE_sbf1, ANGLE_sbf2))
  {
    ANGLE_sc44 = 1.0f;
  }
  else
  {
    ANGLE_sc44 = 0.0f;
  }
  return ANGLE_sc44;;
}

float _ucompare_bvec2(metal::bool2 ANGLE_sbf7, metal::bool2 ANGLE_sbf8)
{
  float ANGLE_sc46;
  if (ANGLE_equal(ANGLE_sbf7, ANGLE_sbf8))
  {
    ANGLE_sc46 = 1.0f;
  }
  else
  {
    ANGLE_sc46 = 0.0f;
  }
  return ANGLE_sc46;;
}

float _ucompare_bvec4(metal::bool4 ANGLE_sbfa, metal::bool4 ANGLE_sbfb)
{
  float ANGLE_sc48;
  if (ANGLE_equal(ANGLE_sbfa, ANGLE_sbfb))
  {
    ANGLE_sc48 = 1.0f;
  }
  else
  {
    ANGLE_sc48 = 0.0f;
  }
  return ANGLE_sc48;;
}

void ANGLE__0_main(constant ANGLE_UniformBuffer & ANGLE_uniformBuffer, thread ANGLE_FragmentOut & ANGLE_fragmentOut, thread ANGLE_FragmentIn & ANGLE_fragmentIn)
{
  ANGLE_fragmentOut._udEQP_FragColor = metal::float4(0.0f, 0.0f, 0.0f, 0.0f);
  float ANGLE_sbfd = 1.0f;
  float ANGLE_sc49 = _ucompare_bvec4((*ANGLE_uniformBuffer.ANGLE__1)._ua, metal::bool4(false, true, true, false));
  ANGLE_sbfd *= ANGLE_sc49;
  float ANGLE_sc4a = _ucompare_ivec3((*ANGLE_uniformBuffer.ANGLE__1)._ub, metal::int3(-4, 8, 4));
  ANGLE_sbfd *= ANGLE_sc4a;
  float ANGLE_sc4b = _ucompare_mat2((*ANGLE_uniformBuffer.ANGLE__1)._uc, metal::float2x2(-1.0f, 9.0f, 5.0f, 4.0f));
  ANGLE_sbfd *= ANGLE_sc4b;
  float ANGLE_sc4c = _ucompare_float((*ANGLE_uniformBuffer._ublockC[0])._ud, -5.0f);
  ANGLE_sbfd *= ANGLE_sc4c;
  float ANGLE_sc4d = _ucompare_mat4((*ANGLE_uniformBuffer._ublockC[0])._ue, metal::float4x4(-7.0f, 2.0f, 2.0f, -6.0f, -2.0f, 9.0f, -5.0f, -4.0f, 8.0f, -5.0f, -6.0f, 2.0f, -5.0f, 4.0f, 7.0f, 7.0f));
  ANGLE_sbfd *= ANGLE_sc4d;
  float ANGLE_sc4e = _ucompare_ivec3((*ANGLE_uniformBuffer._ublockC[0])._uf, metal::int3(-1, -1, 3));
  ANGLE_sbfd *= ANGLE_sc4e;
  float ANGLE_sc4f = _ucompare_int((*ANGLE_uniformBuffer._ublockC[0])._ug._um65, 0);
  ANGLE_sbfd *= ANGLE_sc4f;
  float ANGLE_sc50 = _ucompare_vec2((*ANGLE_uniformBuffer._ublockC[0])._uh, metal::float2(-5.0f, 6.0f));
  ANGLE_sbfd *= ANGLE_sc50;
  float ANGLE_sc51 = _ucompare_float((*ANGLE_uniformBuffer._ublockC[1])._ud, 5.0f);
  ANGLE_sbfd *= ANGLE_sc51;
  float ANGLE_sc52 = _ucompare_mat4((*ANGLE_uniformBuffer._ublockC[1])._ue, metal::float4x4(9.0f, 0.0f, -3.0f, -7.0f, 7.0f, 0.0f, 4.0f, 3.0f, -6.0f, 4.0f, -3.0f, -1.0f, 4.0f, 3.0f, -4.0f, 0.0f));
  ANGLE_sbfd *= ANGLE_sc52;
  float ANGLE_sc53 = _ucompare_ivec3((*ANGLE_uniformBuffer._ublockC[1])._uf, metal::int3(5, 8, 9));
  ANGLE_sbfd *= ANGLE_sc53;
  float ANGLE_sc54 = _ucompare_int((*ANGLE_uniformBuffer._ublockC[1])._ug._um65, -9);
  ANGLE_sbfd *= ANGLE_sc54;
  float ANGLE_sc55 = _ucompare_vec2((*ANGLE_uniformBuffer._ublockC[1])._uh, metal::float2(-2.0f, 6.0f));
  ANGLE_sbfd *= ANGLE_sc55;
  float ANGLE_sc56 = _ucompare_float((*ANGLE_uniformBuffer._ublockC[2])._ud, -3.0f);
  ANGLE_sbfd *= ANGLE_sc56;
  float ANGLE_sc57 = _ucompare_mat4((*ANGLE_uniformBuffer._ublockC[2])._ue, metal::float4x4(-7.0f, -6.0f, 5.0f, 2.0f, -9.0f, 2.0f, 4.0f, 6.0f, 2.0f, 5.0f, -7.0f, -1.0f, 5.0f, 8.0f, -6.0f, -4.0f));
  ANGLE_sbfd *= ANGLE_sc57;
  float ANGLE_sc58 = _ucompare_ivec3((*ANGLE_uniformBuffer._ublockC[2])._uf, metal::int3(8, 6, -1));
  ANGLE_sbfd *= ANGLE_sc58;
  float ANGLE_sc59 = _ucompare_int((*ANGLE_uniformBuffer._ublockC[2])._ug._um65, 5);
  ANGLE_sbfd *= ANGLE_sc59;
  float ANGLE_sc5a = _ucompare_vec2((*ANGLE_uniformBuffer._ublockC[2])._uh, metal::float2(-4.0f, 9.0f));
  ANGLE_sbfd *= ANGLE_sc5a;
  float ANGLE_sc5b = _ucompare_bvec4((*ANGLE_uniformBuffer.ANGLE__2)._ui, metal::bool4(true, true, true, true));
  ANGLE_sbfd *= ANGLE_sc5b;
  float ANGLE_sc5c = _ucompare_bvec2((*ANGLE_uniformBuffer.ANGLE__2)._uj, metal::bool2(true, false));
  ANGLE_sbfd *= ANGLE_sc5c;
  float ANGLE_sc5d = _ucompare_mat4((*ANGLE_uniformBuffer.ANGLE__2)._uk, metal::float4x4(-8.0f, -6.0f, 0.0f, 1.0f, 3.0f, -8.0f, -4.0f, 5.0f, -2.0f, 0.0f, -2.0f, -8.0f, 2.0f, 4.0f, 4.0f, 6.0f));
  ANGLE_sbfd *= ANGLE_sc5d;
  float ANGLE_sc5e = _ucompare_mat4x3((*ANGLE_uniformBuffer.ANGLE__3)._uo, metal::float4x3(0.0f, 5.0f, 3.0f, 1.0f, -4.0f, 1.0f, -8.0f, -6.0f, 0.0f, 2.0f, -1.0f, -9.0f));
  ANGLE_sbfd *= ANGLE_sc5e;
  float ANGLE_sc5f = _ucompare_uvec3((*ANGLE_uniformBuffer.ANGLE__3)._up, metal::uint3(9u, 1u, 2u));
  ANGLE_sbfd *= ANGLE_sc5f;
  float ANGLE_sc60 = _ucompare_mat2((*ANGLE_uniformBuffer.ANGLE__3)._uq, metal::float2x2(5.0f, 7.0f, 8.0f, -8.0f));
  ANGLE_sbfd *= ANGLE_sc60;
  float ANGLE_sc61 = _ucompare_vec4((*ANGLE_uniformBuffer.ANGLE__3)._us, metal::float4(-3.0f, 3.0f, 4.0f, 7.0f));
  ANGLE_sbfd *= ANGLE_sc61;
  ANGLE_fragmentOut._udEQP_FragColor = ANGLE_sc0d(1.0f, ANGLE_fragmentIn._uv_vtxResult, ANGLE_sbfd, 1.0f);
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
        uint32_t ANGLE_sc63 = (ANGLE_angleUniforms.ANGLE_renderArea & 65535u);
        float ANGLE_sc64 = float(ANGLE_sc63);
        uint32_t ANGLE_sc65 = ANGLE_rshift(ANGLE_angleUniforms.ANGLE_renderArea, 16u);
        float ANGLE_sc66 = float(ANGLE_sc65);
        metal::float2 ANGLE_sc67 = ANGLE_sc12(ANGLE_sc64, ANGLE_sc66);
        metal::float2 ANGLE_sc68 = (ANGLE_sc67 * 0.5f);
        metal::float2 ANGLE_sc69 = (ANGLE_invocationFragmentGlobals.gl_FragCoord.xy - ANGLE_sc68);
        metal::float4 ANGLE_sc6a = metal::unpack_snorm4x8_to_float(ANGLE_angleUniforms.ANGLE_flipXY);
        metal::float2 ANGLE_sc6b = (ANGLE_sc69 * ANGLE_sc6a.xy);
        uint32_t ANGLE_sc6c = (ANGLE_angleUniforms.ANGLE_renderArea & 65535u);
        float ANGLE_sc6d = float(ANGLE_sc6c);
        uint32_t ANGLE_sc6e = ANGLE_rshift(ANGLE_angleUniforms.ANGLE_renderArea, 16u);
        float ANGLE_sc6f = float(ANGLE_sc6e);
        metal::float2 ANGLE_sc70 = ANGLE_sc15(ANGLE_sc6d, ANGLE_sc6f);
        metal::float2 ANGLE_sc71 = (ANGLE_sc70 * 0.5f);
        ANGLE_nonConstGlobals.ANGLE_flippedFragCoord.xy = (ANGLE_sc6b + ANGLE_sc71);
        ANGLE__0_main(ANGLE_uniformBuffer, ANGLE_fragmentOut, ANGLE_fragmentIn);
        if (ANGLEMultisampledRendering)
        {
          ANGLE_fragmentOut.ANGLE_metal_SampleMask = ANGLE_angleUniforms.ANGLE_coverageMask;
          uint32_t ANGLE_sc73 = ANGLE_rshift(ANGLE_angleUniforms.ANGLE_misc, 21u);
          uint32_t ANGLE_sc74 = (ANGLE_sc73 & 1u);
          bool ANGLE_sc75 = bool(ANGLE_sc74);
          if (ANGLE_sc75)
          {
            int ANGLE_sc07 = gl_FragCoord.x;
            int ANGLE_sc08 = gl_FragCoord.y;
            ANGLE_sc07 = ANGLE_ilshift(ANGLE_sc07, 1);
            ANGLE_sc08 &= 1;
            ANGLE_sc07 = ANGLE_subInt(ANGLE_sc07, ANGLE_sc08);
            ANGLE_sc07 &= 3;
            float ANGLE_sc0a = metal::saturate(ANGLE_ALPHA0);
            ANGLE_sc0a *= 510.0f;
            int ANGLE_sc0b = ANGLE_ftoi<int>(ANGLE_sc0a);
            uint32_t ANGLE_sc78 = metal::get_num_samples();
            switch (ANGLE_sc78)
            {
              case 2:
                ANGLE_sc07 = ANGLE_ilshift(ANGLE_sc07, 6);
                ANGLE_sc0b = ANGLE_addInt(ANGLE_sc0b, 225);
                ANGLE_sc0b = ANGLE_subInt(ANGLE_sc0b, ANGLE_sc07);
                ANGLE_sc0b = ANGLE_rshift(ANGLE_sc0b, 8);
                ANGLE_sc0b = ANGLE_imul(ANGLE_sc0b, 3);
                ANGLE_sc0b = ANGLE_rshift(ANGLE_sc0b, 1);
                break;
              case 4:
                ANGLE_sc07 = ANGLE_ilshift(ANGLE_sc07, 5);
                ANGLE_sc0b = ANGLE_addInt(ANGLE_sc0b, 113);
                ANGLE_sc0b = ANGLE_subInt(ANGLE_sc0b, ANGLE_sc07);
                ANGLE_sc0b = ANGLE_rshift(ANGLE_sc0b, 7);
                ANGLE_sc0b = ANGLE_ilshift(ANGLE_sc0b, 2);
                ANGLE_sc0b = ANGLE_rshift(1030416, ANGLE_sc0b);
                break;
              case 8:
                ANGLE_sc07 = ANGLE_ilshift(ANGLE_sc07, 4);
                ANGLE_sc0b = ANGLE_addInt(ANGLE_sc0b, 57);
                ANGLE_sc0b = ANGLE_subInt(ANGLE_sc0b, ANGLE_sc07);
                ANGLE_sc0b = ANGLE_rshift(ANGLE_sc0b, 6);
                ANGLE_sc0b = ANGLE_ulshift(4294967295u, ANGLE_sc0b);
                ANGLE_sc0b = (~ANGLE_sc0b);
                break;
            }
            ANGLE_fragmentOut.ANGLE_metal_SampleMask &= ANGLE_sc0b;
          } else {}
        } else {}
      }
    }
    return ANGLE_fragmentOut;;
  }
}

