/*
    EOTF Boost v10.3
    Calibrated for 3rd gen QD-OLEDs P1000 (v9.5.1 calibration and options on the v9.9.3 pipeline)

    Applies a scene-uniform HDR gain from a measured 1D APL compensation table:

        scene gain = compensation(solved APL) ^ strength

    A rolling full-frame histogram estimates raw APL and three boosted response
    points. A bracketed solver finds display-side APL, then temporal smoothing
    in log-gain (stops) space produces the final gain. PQ highlight roll-off
    removes added boost near the configured target, optional edge-aware
    bilateral highlight detail recovery restores local highlight contrast inside
    the compressed roll-off shoulder, and optional fused HDR Fast neural
    sharpening (9->4->4->1 D4 CNN with FrameGen-safe camera-pan motion boost)
    enhances fine detail before boost with built-in perceptual anti-halo
    protection and zero sharpening work when disabled.

    File layout:
      1. Compile-Time Feature Switches
      2. Monitor Calibration & Measured Data  <-- edit here to port to another panel
      3. UI Controls & Related Tuning Constants
      4. Internal Pipeline Layout & GPU Resources
      5. Color Science, PQ/EOTF, LUT & Roll-Off Math
      6. Optional Debug Graph Simulation & Rendering
      7. Live APL Measurement & Solver Passes (Passes 0 - 4)
      8. OSD Rendering
      9. Highlight Detail Recovery Passes (Pass 5)
     10. HDR Neural Sharpening, Main Output Pass, Optional Graph Passes & Technique (Pass 6)

    Max Raw Nits is tracked only while the OSD is visible.
    Each scheduled measurement advances one rolling phase. Rendering continues every execution.
*/

#include "ReShade.fxh"

// Isolate all owned textures by effect filename, including identical shader copies.
// Keep this alias list in sync with the texture declarations below.
#if !defined(__FILE_NAME_HASH__)
    #error "X36 requires ReShade 6.0 or newer for automatic texture isolation."
#endif
#define X36_TEXTURE_JOIN_IMPL(name, suffix) name ## suffix
#define X36_TEXTURE_JOIN(name, suffix) X36_TEXTURE_JOIN_IMPL(name, suffix)
#define TexAPL X36_TEXTURE_JOIN(X36_TexAPL_, __FILE_NAME_HASH__)
#define TexCandidateBoostParams X36_TEXTURE_JOIN(X36_TexCandidateBoostParams_, __FILE_NAME_HASH__)
#define TexBoostParams X36_TEXTURE_JOIN(X36_TexBoostParams_, __FILE_NAME_HASH__)
#define PQHDRLUTTexture X36_TEXTURE_JOIN(X36_PQHDRLUTTexture_, __FILE_NAME_HASH__)
#define TexAPLInstant X36_TEXTURE_JOIN(X36_TexAPLInstant_, __FILE_NAME_HASH__)
#define TexAPLMeasurementClock X36_TEXTURE_JOIN(X36_TexAPLMeasurementClock_, __FILE_NAME_HASH__)
#define TexAPLPrev X36_TEXTURE_JOIN(X36_TexAPLPrev_, __FILE_NAME_HASH__)
#define TexAPLFastPQNits X36_TEXTURE_JOIN(X36_TexAPLFastPQNits_, __FILE_NAME_HASH__)
#define TexPQFrameNits X36_TEXTURE_JOIN(X36_TexPQFrameNits_, __FILE_NAME_HASH__)
#define TexPQFrameBoost X36_TEXTURE_JOIN(X36_TexPQFrameBoost_, __FILE_NAME_HASH__)
#define TexAPLRowHistCount X36_TEXTURE_JOIN(X36_TexAPLRowHistCount_, __FILE_NAME_HASH__)
#define TexAPLRowHistOffset10 X36_TEXTURE_JOIN(X36_TexAPLRowHistOffset10_, __FILE_NAME_HASH__)
#define TexAPLRowHistMaxNits X36_TEXTURE_JOIN(X36_TexAPLRowHistMaxNits_, __FILE_NAME_HASH__)
#define TexAPLRowMeta X36_TEXTURE_JOIN(X36_TexAPLRowMeta_, __FILE_NAME_HASH__)
#define TexHLPQ_A X36_TEXTURE_JOIN(X36_TexHLPQ_A_, __FILE_NAME_HASH__)
#define TexHLPQ_B X36_TEXTURE_JOIN(X36_TexHLPQ_B_, __FILE_NAME_HASH__)
#define TexNeuralMotionPrev X36_TEXTURE_JOIN(X36_TexNeuralMotionPrev_, __FILE_NAME_HASH__)
#define TexNeuralMotionClock X36_TEXTURE_JOIN(X36_TexNeuralMotionClock_, __FILE_NAME_HASH__)
#define TexNeuralMotionState X36_TEXTURE_JOIN(X36_TexNeuralMotionState_, __FILE_NAME_HASH__)
#define TexGraphParams X36_TEXTURE_JOIN(X36_TexGraphParams_, __FILE_NAME_HASH__)
#define TexGraphProjection X36_TEXTURE_JOIN(X36_TexGraphProjection_, __FILE_NAME_HASH__)
#define TexGraphCurves X36_TEXTURE_JOIN(X36_TexGraphCurves_, __FILE_NAME_HASH__)
#define TexGraphLines X36_TEXTURE_JOIN(X36_TexGraphLines_, __FILE_NAME_HASH__)


// ============================================================================
// 1. COMPILE-TIME FEATURE SWITCHES & PREPROCESSOR OPTIONS
// ============================================================================

#ifndef BUFFER_COLOR_SPACE
    #define BUFFER_COLOR_SPACE 0
#endif

#ifndef PQHDRLUT_ENABLE
    #define PQHDRLUT_ENABLE 0
#endif

#if PQHDRLUT_ENABLE
    #ifndef PQHDRLUT_SIZE
        #define PQHDRLUT_SIZE 65
    #endif
    #ifndef PQHDRLUT_FILE
        #define PQHDRLUT_FILE "PQHDRLUT.cube"
    #endif
#endif

// Experimental features, compiled out by default. Set to 1 in the Preprocessor definitions to enable.
// Experimental APL metric, set by preprocessor: 0 = Luma (calibrated default), 1 = RGB Mean,
// 2 = Blend of MaxRGB and RGB Mean (exposes a weight slider).
#ifndef APL_METRIC_MODE
    #define APL_METRIC_MODE 0
#endif
#if APL_METRIC_MODE < 0 || APL_METRIC_MODE > 2
    #error "APL_METRIC_MODE must be 0, 1 or 2"
#endif
#ifndef ENABLE_LOW_APL_LIFT
    #define ENABLE_LOW_APL_LIFT 0
#endif
#ifndef ENABLE_NEAR_BLACK_LIFT
    #define ENABLE_NEAR_BLACK_LIFT 0
#endif

#ifndef PER_APL_BOOST_STRENGTH_ENABLE
    #define PER_APL_BOOST_STRENGTH_ENABLE 1
#endif

#ifndef ENABLE_APL_GRAPH
    #define ENABLE_APL_GRAPH 0
#endif

#ifndef ENABLE_UI_TOOLTIPS
    #define ENABLE_UI_TOOLTIPS 1
#endif

// 0 strips the HDR pipeline at compile time in confirmed SDR (BUFFER_COLOR_SPACE == 1) for minimal runtime cost,
// while keeping the full pipeline compiled for HDR and Unknown (0, e.g. add-on custom render targets).
// 1 keeps the full pipeline compiled in confirmed SDR as well for manual PQ/scRGB override.
#ifndef ALLOW_SDR_MANUAL_OVERRIDE
    #define ALLOW_SDR_MANUAL_OVERRIDE 0
#endif

#if (BUFFER_COLOR_SPACE != 1) || (ALLOW_SDR_MANUAL_OVERRIDE != 0)
    #define HDR_PIPELINE_COMPILED 1
#else
    #define HDR_PIPELINE_COMPILED 0
#endif

// 0 refreshes all rows each frame. N refreshes one of N interleaved row phases.
#ifndef APL_FULLFRAME_ROLLING_PHASES
    #define APL_FULLFRAME_ROLLING_PHASES 6
#endif

// UI tooltips can be removed at compile time.
#if ENABLE_UI_TOOLTIPS
    #define UI_TOOLTIP(text) ui_tooltip = text;
#else
    #define UI_TOOLTIP(text)
#endif


// ============================================================================
// 2. MONITOR CALIBRATION & MEASURED DATA
//    Edit this section to port the shader to a different OLED monitor.
// ============================================================================

// Monitor-specific default UI targets and slider bounds.
#define MONITOR_DEFAULT_REF_WHITE_NITS  1000.0
#define MONITOR_REF_WHITE_SLIDER_MAX    1500.0
#define MONITOR_DEFAULT_ROLLOFF_NITS    1000.0
#define MONITOR_ROLLOFF_SLIDER_MAX      1500.0
#define MONITOR_DEFAULT_FREEZE_APL      0.0
#define MONITOR_DEFAULT_GRAPH_AXIS_NITS 1000.0

// Dense live 1D APL compensation table (REQUIRED when porting to another monitor).
// Values in COMP_APL_1D correspond to APL percentages in COMP_APL_POINTS.
static const int COMP_APL_COUNT = 20;

static const float COMP_APL_POINTS[COMP_APL_COUNT] =
{
    3.000000,
    5.000000,
    7.000000,
    10.000000,
    12.000000,
    14.000000,
    16.000000,
    18.000000,
    20.000000,
    22.000000,
    25.000000,
    30.000000,
    35.000000,
    40.000000,
    50.000000,
    60.000000,
    70.000000,
    80.000000,
    90.000000,
    100.000000
};

// 20-point table covering 3-100% APL for a 1000-nit-peak panel.
// Anchors kept exactly from the original measured table: 3, 5, 7, 10, 14, 18, 22, 25, 35, 50 % APL.
// 3-50% between anchors: monotone cubic (PCHIP) fit.
// 100% APL is derived from the measured full-field window (1000.93 nit input / 254.02 nit output = 3.9404x).
// 60-90% are not measured: a smooth saturating roll-off that continues the slope at 50% and lands on the 100% point.
// Below 3% APL the lookup holds 1.0. The full range is used unless Enable Compensation Freeze is on.
static const float COMP_APL_1D[COMP_APL_COUNT] =
{
    1.000000, // 3%
    1.352556, // 5%
    1.673813, // 7%
    2.151376, // 10%
    2.327354, // 12%
    2.455437, // 14%
    2.556010, // 16%
    2.636610, // 18%
    2.702822, // 20%
    2.760512, // 22%
    2.839076, // 25%
    2.956634, // 30%
    3.064304, // 35%
    3.164682, // 40%
    3.345667, // 50%
    3.499705, // 60%
    3.633765, // 70%
    3.750438, // 80%
    3.851980, // 90%
    3.940353 // 100%
};


// Alternate FO32 table (selectable in the UI) for the FO32U2P / FO32U2 / FO32 monitors.
// Review window peaks (nits): 1% 1056, 5% 787, 10% 484, 25% 386, 50% 326, 75% 295, 100% 275.
// The review curve is a power law from 10% to 100% APL: L = 484 * (APL / 10)^-0.2454 (fits all readings within 0.15%).
// Below 10% a smooth log-log curve follows the steep knee through the 1% and 5% readings (shape read from the chart).
// Compensation = 1000.93 nit signal / window peak, floored at 1.0, matching how the default table is defined.
// This table has its own APL axis (1-100%).
static const float COMP_APL_POINTS_ALT[COMP_APL_COUNT] =
{
    1.000000,
    2.000000,
    3.000000,
    4.000000,
    5.000000,
    6.000000,
    7.000000,
    8.000000,
    9.000000,
    10.000000,
    12.000000,
    15.000000,
    20.000000,
    25.000000,
    30.000000,
    40.000000,
    50.000000,
    60.000000,
    75.000000,
    100.000000
};

static const float COMP_APL_1D_ALT[COMP_APL_COUNT] =
{
    1.000000, // 1%
    1.047694, // 2%
    1.120511, // 3%
    1.194125, // 4%
    1.271833, // 5%
    1.413574, // 6%
    1.616536, // 7%
    1.818527, // 8%
    1.977822, // 9%
    2.068042, // 10%
    2.162671, // 12%
    2.284400, // 15%
    2.451501, // 20%
    2.589488, // 25%
    2.707977, // 30%
    2.906062, // 40%
    3.069634, // 50%
    3.210094, // 60%
    3.390778, // 75%
    3.638810 // 100%
};

// Measured APL data used by the optional graph and per-APL controls.
static const int GRAPH_APL_COUNT = 10;
static const int NIT_COUNT = 24;


static const float GRAPH_APL_POINTS[GRAPH_APL_COUNT] =
{
    3.000000, 5.000000, 7.000000, 10.000000, 14.000000, 18.000000, 22.000000, 25.000000, 35.000000, 50.000000
};

static const float NIT_POINTS[NIT_COUNT] =
{
    10.302358, 13.132379, 16.611621, 20.870708, 26.064850, 32.378420, 40.030390, 49.280814, 60.438551, 73.870492, 90.012580, 109.383004, 130.598006, 157.390856, 190.634650, 230.369755, 282.836899, 334.517130, 400.180165, 480.942985, 580.341000, 702.414628, 840.814884, 1000.932391
};


#if ENABLE_APL_GRAPH
// Measured 2D APL x Nit compensation table and window curves (used only by the optional debug graph).
static const float GRAPH_COMP_TABLE_2D[GRAPH_APL_COUNT * NIT_COUNT] =
{

    1.000000, 1.000000, 1.000000, 1.000000, 1.000000, 1.000000, 1.000000, 1.000000,
    1.000000, 1.000000, 1.000000, 1.000000, 1.000000, 1.000000, 1.000000, 1.000000,
    1.000000, 1.000000, 1.000000, 1.000000, 1.000000, 1.000000, 1.000000, 1.000000,


    1.275485, 1.279098, 1.298112, 1.311262, 1.320233, 1.306626, 1.336365, 1.320144,
    1.337008, 1.337614, 1.354279, 1.352556, 1.347158, 1.353409, 1.354995, 1.357722,
    1.360410, 1.379355, 1.375188, 1.377428, 1.380128, 1.378296, 1.394903, 1.403779,


    1.636865, 1.586585, 1.600228, 1.632120, 1.646603, 1.656140, 1.653732, 1.648574,
    1.659723, 1.638967, 1.676518, 1.673813, 1.667162, 1.672429, 1.678772, 1.682167,
    1.684833, 1.688457, 1.682479, 1.705485, 1.708849, 1.722217, 1.732755, 1.743012,


    2.222370, 2.139135, 2.131274, 2.103239, 2.119450, 2.139539, 2.144950, 2.119860,
    2.154030, 2.144674, 2.181553, 2.151376, 2.139477, 2.150906, 2.153600, 2.140693,
    2.162291, 2.190399, 2.181303, 2.170379, 2.194950, 2.195467, 2.208124, 2.226317,


    2.574646, 2.466301, 2.477981, 2.440763, 2.439207, 2.453153, 2.457554, 2.437744,
    2.459988, 2.467005, 2.474901, 2.455437, 2.446400, 2.453859, 2.454635, 2.467066,
    2.467625, 2.465686, 2.466095, 2.466487, 2.476404, 2.484286, 2.496364, 2.518080,


    2.748700, 2.653554, 2.657380, 2.630880, 2.595614, 2.617234, 2.624612, 2.604644,
    2.621808, 2.624117, 2.640117, 2.636610, 2.604680, 2.617061, 2.615594, 2.612188,
    2.617207, 2.621120, 2.624654, 2.626987, 2.640365, 2.633628, 2.665580, 2.675877,


    2.916959, 2.818433, 2.786699, 2.777913, 2.748502, 2.748234, 2.764812, 2.754077,
    2.767587, 2.764558, 2.776648, 2.760512, 2.734844, 2.742903, 2.740379, 2.745571,
    2.753666, 2.757212, 2.750390, 2.758649, 2.770630, 2.772743, 2.790399, 2.814688,


    3.005716, 2.911831, 2.892784, 2.875547, 2.824210, 2.833016, 2.856895, 2.834469,
    2.853785, 2.843423, 2.864118, 2.839076, 2.816207, 2.827746, 2.825887, 2.840115,
    2.842497, 2.844660, 2.835615, 2.839335, 2.859106, 2.857170, 2.876447, 2.900269,


    3.227778, 3.139621, 3.086106, 3.101464, 3.053503, 3.050585, 3.063989, 3.034956,
    3.074032, 3.056235, 3.082187, 3.064304, 3.033025, 3.038294, 3.037854, 3.051513,
    3.057893, 3.059339, 3.042766, 3.063924, 3.067941, 3.076905, 3.098045, 3.124520,

   
    3.605147, 3.469041, 3.422317, 3.396852, 3.379085, 3.350383, 3.331431, 3.333736,
    3.385554, 3.346382, 3.380603, 3.345667, 3.325029, 3.308191, 3.317324, 3.329362,
    3.338411, 3.331323, 3.321922, 3.330550, 3.342307, 3.347892, 3.376754, 3.407354
};


// Measured 2D data used only by graph projection.
static const int FULLFIELD_100_COUNT = 33;

static const float FULLFIELD_100_INPUT_NITS[FULLFIELD_100_COUNT] =
{
    0.000000, 0.011931, 0.054452, 0.138304, 0.282443, 0.521309, 0.865680, 1.384067,
    2.082348, 3.035066, 4.374848, 6.086059, 8.324707, 11.363916, 15.134164, 19.949442,
    26.352272, 34.156536, 43.978027, 56.870362, 72.413132, 92.698470, 117.036078, 147.265282,
    186.502536, 233.369755, 291.383762, 366.488542, 456.037005, 566.771366, 710.083776, 881.023134,
    1000.932000
};

static const float FULLFIELD_100_MEASURED_NITS[FULLFIELD_100_COUNT] =
{
    0.000000, 0.000000, 0.025553, 0.118012, 0.288831, 0.591004, 0.975432, 1.522651,
    2.381936, 3.378590, 5.068168, 6.945428, 9.627818, 12.967435, 16.961642, 20.195403,
    23.503979, 30.959431, 35.582524, 38.937325, 42.492201, 45.812047, 49.682839, 59.134684,
    70.803150, 84.266779, 100.396451, 118.819227, 140.396332, 166.118513, 196.873554, 230.232825,
    254.021011
};


static const int FULLFIELD_50_COUNT = 33;

static const float FULLFIELD_50_MEASURED_NITS[FULLFIELD_50_COUNT] =
{
    0.000000, 0.000000, 0.019611, 0.097831, 0.249949, 0.526106, 0.889249, 1.411673,
    2.227720, 3.168462, 4.802616, 6.558748, 9.185429, 12.424980, 16.227606, 19.369587,
    23.859118, 31.436385, 40.137642, 53.197343, 65.392805, 74.547320, 80.127169, 85.519747,
    92.611297, 100.748551, 119.449653, 140.743873, 167.553173, 195.406956, 234.022413, 272.116401,
    300.507285
};

static const int FULLFIELD_25_COUNT = 33;

static const float FULLFIELD_25_MEASURED_NITS[FULLFIELD_25_COUNT] =
{
    0.000000, 0.000000, 0.020193, 0.098958, 0.253351, 0.530072, 0.894046, 1.417652,
    2.236172, 3.175224, 4.814092, 6.578921, 9.210201, 12.453936, 16.233701, 19.360823,
    24.324769, 31.664910, 40.662945, 53.441695, 68.002699, 88.193059, 111.606274, 135.299708,
    149.261837, 161.082050, 170.971315, 185.138530, 201.136027, 234.942743, 280.942968, 325.624744,
    359.448525
};

static const int FULLFIELD_15_COUNT = 33;

static const float FULLFIELD_15_MEASURED_NITS[FULLFIELD_15_COUNT] =
{
    0.000000, 0.000000, 0.024520, 0.114708, 0.280640, 0.581359, 0.958295, 1.494907,
    2.323773, 3.286472, 4.984005, 6.824739, 9.518044, 12.823650, 16.687334, 19.874191,
    24.870417, 32.192746, 41.126911, 53.811406, 68.639696, 88.228024, 111.933290, 142.016629,
    178.322722, 218.856152, 244.621474, 264.975028, 281.601565, 303.076471, 321.154317, 374.958739,
    410.885700
};

static const int FULLFIELD_10_COUNT = 33;

static const float FULLFIELD_10_MEASURED_NITS[FULLFIELD_10_COUNT] =
{
    0.000000, 0.000000, 0.023311, 0.111391, 0.276822, 0.572010, 0.949903, 1.489990,
    2.313793, 3.300262, 4.981862, 6.854603, 9.544428, 12.853254, 16.722919, 20.305498,
    26.128305, 33.665465, 42.636117, 55.207774, 69.932789, 89.672005, 112.739759, 141.994701,
    180.269676, 227.876442, 287.603899, 341.189386, 373.286063, 401.007822, 427.822267, 459.211151,
    468.045533
};

#endif


// ============================================================================
// 3. UI CONTROLS & RELATED TUNING CONSTANTS
// ============================================================================

uniform bool EnableEOTFBoost <
    ui_label = "Enable EOTF Boost";
    UI_TOOLTIP("Enables APL-based HDR brightness compensation.")
> = true;

uniform float APLReferenceWhiteNits <
    ui_type = "slider";
    ui_min = 10.0; ui_max = MONITOR_REF_WHITE_SLIDER_MAX; ui_step = 1.0;
    ui_label = "APL Reference White (nits)";
    UI_TOOLTIP("Sets the luminance represented by 100% APL.")
> = MONITOR_DEFAULT_REF_WHITE_NITS;

uniform int CompensationTableSelect <
    ui_type = "combo";
    ui_items = "Measured + Derived (Default)\0FO32 (Review Windows 1-100%)\0";
    ui_label = "Compensation Table";
    UI_TOOLTIP("Selects which 1D APL compensation table is used. The graph and per-APL tables are not affected.")
> = 0;

uniform float CompensationFreezeAPLPercent <
    ui_type = "slider";
    ui_min = 0.0; ui_max = 95.0; ui_step = 0.1;
    ui_label = "Compensation Freeze APL %";
    UI_TOOLTIP("Holds compensation at this solved APL for all higher APL values. 0 = disabled (the full compensation table is used).")
> = MONITOR_DEFAULT_FREEZE_APL;

uniform float MaxAPLBoostStrength <
    ui_type = "slider";
    ui_min = 0.0; ui_max = 1.0; ui_step = 0.01;
    ui_label = "Global APL Boost Strength";
    UI_TOOLTIP("Scales measured compensation. 1.0 applies the full correction.")
> = 0.4;


#if PER_APL_BOOST_STRENGTH_ENABLE
uniform bool EnablePerAPLBoostStrength <
    ui_label = "Enable Per-APL Boost Strength";
    UI_TOOLTIP("Uses the per-APL strength controls instead of the global strength.")
> = true;

uniform float APLBoostStrength03 <
    ui_type = "slider";
    ui_min = 0.0; ui_max = 1.0; ui_step = 0.01;
    ui_category = "Advanced Per-APL Boost Strength";
    ui_category_closed = true;
    ui_label = "APL 3% Boost Strength";
    UI_TOOLTIP("Sets boost strength at 3% APL.")
> = 0.30;

uniform float APLBoostStrength05 <
    ui_type = "slider";
    ui_min = 0.0; ui_max = 1.0; ui_step = 0.01;
    ui_category = "Advanced Per-APL Boost Strength";
    ui_category_closed = true;
    ui_label = "APL 5% Boost Strength";
    UI_TOOLTIP("Sets boost strength at 5% APL.")
> = 0.50;

uniform float APLBoostStrength07 <
    ui_type = "slider";
    ui_min = 0.0; ui_max = 1.0; ui_step = 0.01;
    ui_category = "Advanced Per-APL Boost Strength";
    ui_category_closed = true;
    ui_label = "APL 7% Boost Strength";
    UI_TOOLTIP("Sets boost strength at 7% APL.")
> = 0.55;

uniform float APLBoostStrength10 <
    ui_type = "slider";
    ui_min = 0.0; ui_max = 1.0; ui_step = 0.01;
    ui_category = "Advanced Per-APL Boost Strength";
    ui_category_closed = true;
    ui_label = "APL 10% Boost Strength";
    UI_TOOLTIP("Sets boost strength at 10% APL.")
> = 0.50;

uniform float APLBoostStrength14 <
    ui_type = "slider";
    ui_min = 0.0; ui_max = 1.0; ui_step = 0.01;
    ui_category = "Advanced Per-APL Boost Strength";
    ui_category_closed = true;
    ui_label = "APL 14% Boost Strength";
    UI_TOOLTIP("Sets boost strength at 14% APL.")
> = 0.45;

uniform float APLBoostStrength18 <
    ui_type = "slider";
    ui_min = 0.0; ui_max = 1.0; ui_step = 0.01;
    ui_category = "Advanced Per-APL Boost Strength";
    ui_category_closed = true;
    ui_label = "APL 18% Boost Strength";
    UI_TOOLTIP("Sets boost strength at 18% APL.")
> = 0.40;

uniform float APLBoostStrength22 <
    ui_type = "slider";
    ui_min = 0.0; ui_max = 1.0; ui_step = 0.01;
    ui_category = "Advanced Per-APL Boost Strength";
    ui_category_closed = true;
    ui_label = "APL 22% Boost Strength";
    UI_TOOLTIP("Sets boost strength at 22% APL.")
> = 0.38;

uniform float APLBoostStrength25 <
    ui_type = "slider";
    ui_min = 0.0; ui_max = 1.0; ui_step = 0.01;
    ui_category = "Advanced Per-APL Boost Strength";
    ui_category_closed = true;
    ui_label = "APL 25% Boost Strength";
    UI_TOOLTIP("Sets boost strength at 25% APL.")
> = 0.36;

uniform float APLBoostStrength35 <
    ui_type = "slider";
    ui_min = 0.0; ui_max = 1.0; ui_step = 0.01;
    ui_category = "Advanced Per-APL Boost Strength";
    ui_category_closed = true;
    ui_label = "APL 35% Boost Strength";
    UI_TOOLTIP("Sets boost strength at 35% APL.")
> = 0.34;

uniform float APLBoostStrength50 <
    ui_type = "slider";
    ui_min = 0.0; ui_max = 1.0; ui_step = 0.01;
    ui_category = "Advanced Per-APL Boost Strength";
    ui_category_closed = true;
    ui_label = "APL 50% Boost Strength";
    UI_TOOLTIP("Sets boost strength at 50% APL.")
> = 0.34;
#endif


uniform float BoostRollOff <
    ui_type = "slider";
    ui_min = 0.0; ui_max = MONITOR_ROLLOFF_SLIDER_MAX; ui_step = 1.0;
    ui_label = "Boost Roll-Off Target (nits)";
    UI_TOOLTIP("Sets the luminance where added boost fades to zero.")
> = MONITOR_DEFAULT_ROLLOFF_NITS;

uniform bool EnableHighlightDetailRecovery <
    ui_label = "Enable Highlight Detail Recovery";
    UI_TOOLTIP("Restores local highlight contrast compressed by Boost Roll-Off using an edge-aware bilateral filter.")
> = true;

// Highlight Detail Recovery tuning constants (edit here if needed).
static const float HIGHLIGHT_DETAIL_RECOVERY = 0.75; // Fixed strength
static const float HIGHLIGHT_DETAIL_RADIUS     = 2.0;   // Bilateral stride (0.5 - 4.0)
static const float HIGHLIGHT_DETAIL_EDGE_SIGMA = 0.065; // Bilateral PQ range sigma (0.02 - 0.15)


uniform bool EnableNeuralSharpen <
    ui_label = "Enable HDR Neural Sharpening";
    UI_TOOLTIP("Applies lightweight 2D HDR-trained neural sharpening")
> = false;

uniform float NeuralSharpenIntensity <
    ui_type = "slider";
    ui_min = 0.0; ui_max = 2.0; ui_step = 0.05;
    ui_label = "Sharpening Intensity";
    UI_TOOLTIP("Base stationary HDR neural sharpening strength. Set to 0.0 with Motion Boost > 0 for pan-only sharpening.")
> = 0.25;

uniform float NeuralSharpenMotionBoost <
    ui_type = "slider";
    ui_min = 0.0; ui_max = 2.0; ui_step = 0.05;
    ui_label = "Sharpening Motion Boost";
    UI_TOOLTIP("Extra HDR neural sharpening added during camera pans to counteract TAA / FrameGen motion blur. Set to 0.0 to disable motion tracking completely.")
> = 0.0;

// HDR neural sharpening motion-adaptation constants.
static const float NEURAL_SHARPEN_MOTION_SENSITIVITY = 1.0;
static const float NEURAL_SHARPEN_MOTION_DECAY_MS    = 140.0;

uniform bool EnableColorPreservingBoostMode <
    ui_label = "Preserve Color by Reducing Boost";
    UI_TOOLTIP("Reduces boost near channel limits to preserve RGB ratios. The strength below scales the effect.")
> = false;

uniform float ColorPreservingBoostPercent <
    ui_type = "slider";
    ui_min = 0.0; ui_max = 100.0; ui_step = 1.0;
    ui_label = "Color Preservation Strength (%)";
    UI_TOOLTIP("Only used when the toggle above is on. 100% = full boost reduction near channel limits, lower values blend toward the unlimited boost.")
> = 100.0;

bool IsColorPreserveEnabled()
{
    return EnableColorPreservingBoostMode && ColorPreservingBoostPercent > 0.0;
}

// Soft-limiter knee fraction for Preserve Color by Reducing Boost (0.0 - 1.0).
static const float COLOR_PRESERVING_BOOST_KNEE = 0.85;

uniform int HDRSaturationPercent <
    ui_type = "slider";
    ui_label = "HDR Saturation (%)";
    ui_min = 0; ui_max = 150; ui_step = 1;
    UI_TOOLTIP("Preserves signal luminance. 100% keeps the original color. Increases taper near channel limits.")
> = 100;


uniform int APLInputMode <
    ui_category = "Advanced";
    ui_category_closed = true;
    ui_type = "combo";
    ui_items = "scRGB Normalized\0PQ Decoded Normalized\0Auto\0";
    ui_label = "APL Input Mode";
    UI_TOOLTIP("Selects scRGB, PQ, or Auto detection from ReShade's buffer color space. Auto bypasses in SDR and Unknown; manual PQ/scRGB stays available in Unknown (set ALLOW_SDR_MANUAL_OVERRIDE=1 to also allow manual override in confirmed SDR).")
> = 2;

uniform float SIGNAL_REFERENCE_NITS <
    ui_category = "Advanced";
    ui_category_closed = true;
    ui_type = "slider";
    ui_min = 1.0; ui_max = 200.0; ui_step = 1.0;
    ui_label = "scRGB Signal Reference (nits)";
    UI_TOOLTIP("Sets the nits represented by scRGB value 1.0.")
> = 80.0;

uniform int APLMeasurementRate <
    ui_category = "Advanced";
    ui_category_closed = true;
    ui_type = "slider";
    ui_min = 0; ui_max = 360; ui_step = 1;
    ui_label = "APL Measurement Rate (Hz)";
    UI_TOOLTIP("Targets this many histogram phase updates per second. 0 updates every execution. Six updates refresh the full histogram by default.")
> = 0;

uniform float BoostRollOffShape <
    ui_category = "Advanced";
    ui_category_closed = true;
    ui_type = "slider";
    ui_min = 0.25; ui_max = 4.0; ui_step = 0.01;
    ui_label = "Boost Roll-Off Shape";
    UI_TOOLTIP("Controls the roll-off knee. Lower values start later; higher values start earlier.")
> = 1.25;

uniform float TransitionSpeed <
    ui_category = "Advanced";
    ui_category_closed = true;
    ui_type = "slider";
    ui_min = 0.0; ui_max = 2.0; ui_step = 0.01;
    ui_label = "Boost Smoothing Time (s)";
    UI_TOOLTIP("Exponential smoothing time constant in log-gain (stops) space on every effect frame. 0 applies the target immediately.")
> = 0.25;

uniform float TransitionFallScale <
    ui_category = "Advanced";
    ui_category_closed = true;
    ui_type = "slider";
    ui_min = 0.1; ui_max = 2.0; ui_step = 0.05;
    ui_label = "Drop Smoothing Scale";
    UI_TOOLTIP("Scales Boost Smoothing Time when boost is decreasing (bright-to-dark). 1.0 = symmetric rise/fall; lower values release boost faster to prevent dark-scene flash.")
> = 0.5;

#if APL_METRIC_MODE == 2
uniform float APLMetricBlendMaxWeight <
    ui_category = "Advanced";
    ui_category_closed = true;
    ui_type = "slider";
    ui_min = 0.0; ui_max = 100.0; ui_step = 1.0;
    ui_label = "[Experimental] Blend MaxRGB Weight (%)";
    UI_TOOLTIP("0% = RGB Mean, 100% = MaxRGB per pixel. Only present when APL_METRIC_MODE is 2.")
> = 50.0;
#else
static const float APLMetricBlendMaxWeight = 50.0;
#endif
static const int APLMetricMode = APL_METRIC_MODE;

#if ENABLE_LOW_APL_LIFT
uniform float LowAPLLift <
    ui_category = "Advanced";
    ui_category_closed = true;
    ui_type = "slider";
    ui_min = 1.0; ui_max = 1.5; ui_step = 0.01;
    ui_label = "[Experimental] Low-APL Lift (x)";
    UI_TOOLTIP("Experimental. Extra APL-independent gain for dim scenes, to offset panel modes that dim low-APL content (e.g. APL Stabilize High). Not backed by measurement. 1.0 = off. Fades out as APL rises.")
> = 1.0;

uniform float LowAPLLiftCutoffPercent <
    ui_category = "Advanced";
    ui_category_closed = true;
    ui_type = "slider";
    ui_min = 0.5; ui_max = 30.0; ui_step = 0.5;
    ui_label = "[Experimental] Low-APL Lift Cutoff (APL %)";
    UI_TOOLTIP("Experimental. The lift is held at full strength up to a third of this APL, then fades smoothly to exactly zero at it. No lift is applied at or above it.")
> = 3;
#endif

#if ENABLE_NEAR_BLACK_LIFT
uniform float NearBlackLiftNits <
    ui_category = "Advanced";
    ui_category_closed = true;
    ui_type = "slider";
    ui_min = 0.0; ui_max = 5.0; ui_step = 0.01;
    ui_label = "[Experimental] Near-Black Lift (nits)";
    UI_TOOLTIP("Experimental. Adds a smooth pedestal lift to deep shadow detail without raising pure black. 0 = disabled.")
> = 0.0;

uniform float NearBlackLiftRangeNits <
    ui_category = "Advanced";
    ui_category_closed = true;
    ui_type = "slider";
    ui_min = 0.5; ui_max = 10.0; ui_step = 0.1;
    ui_label = "[Experimental] Near-Black Lift Range (nits)";
    UI_TOOLTIP("Experimental. Luminance range over which the near-black lift smoothly tapers off.")
> = 1.0;
#endif

bool IsNearBlackLiftActive()
{
#if ENABLE_NEAR_BLACK_LIFT
    return NearBlackLiftNits > 1e-6;
#else
    return false;
#endif
}

#if PQHDRLUT_ENABLE
uniform bool EnablePQHDRLUT <
    ui_label = "Enable PQ HDR LUT";
    UI_TOOLTIP("Applies PQHDRLUT.cube after boost, or directly when boost is disabled.")
> = true;

uniform int PQHDRLUTInputColorSpace <
    ui_category = "Optional HDR LUT Calibration";
    ui_category_closed = true;
    ui_type = "combo";
    ui_items = "Auto\0HDR10 PQ / Rec.2020\0scRGB / linear Rec.709\0";
    ui_label = "LUT Input Color Space";
    UI_TOOLTIP("Selects the LUT input color space. Auto uses ReShade's reported buffer color space.")
> = 0;
#endif

uniform bool ShowOSD <
    ui_label = "Show APL Stats";
    UI_TOOLTIP("Shows raw APL, solved APL, Max Raw Nits, and input mode. Max tracking runs only while visible.")
> = false;

uniform float OSDBrightness <
    ui_type = "slider";
    ui_min = 0.01; ui_max = 1.0; ui_step = 0.01;
    ui_label = "OSD Brightness";
    UI_TOOLTIP("Sets OSD and graph brightness.")
> = 0.5;

uniform uint MeasurementClockMs < source = "timer"; >;

#if ENABLE_APL_GRAPH
uniform bool ShowAPLGraph <
    ui_label = "Show APL EOTF Debug Graph";
    UI_TOOLTIP("Shows identity, measured, remapped, predicted-output, and optional BT.2390 reference curves.")
> = true;

uniform bool GraphShowBT2390Reference <
    ui_label = "Graph Show BT.2390-Style Reference";
    UI_TOOLTIP("Shows the BT.2390-style reference curve.")
> = false;

uniform bool GraphUseFullFieldWindowProjection <
    ui_label = "Graph Use Window Projection";
    UI_TOOLTIP("Uses measured window data instead of the fixed-APL graph.")
> = true;

uniform int GraphProjectionWindowSize <
    ui_type = "combo";
    ui_items = "100% Window\0 50% Window\0 25% Window\0 15% Window\0 10% Window\0";
    ui_label = "Graph Projection Window Size";
    UI_TOOLTIP("Selects the measured window data used by the graph.")
> = 0;

uniform float GraphAPLIndex <
    ui_type = "slider";
    ui_min = 0.0; ui_max = 50.0; ui_step = 0.01;
    ui_label = "Graph APL (%)";
    UI_TOOLTIP("Sets the raw APL used by the fixed-APL graph.")
> = 50.0;

uniform float GraphInputSignalLimitNits <
    ui_type = "slider";
    ui_min = 0.0; ui_max = 4000.0; ui_step = 1.0;
    ui_label = "Graph Input Signal Limit (nits)";
    UI_TOOLTIP("Caps the graph input signal. 0 disables the cap.")
> = 0.0;

uniform float GraphAxisMaxNits <
    ui_type = "slider";
    ui_min = 100.0; ui_max = 10000.0; ui_step = 1.0;
    ui_label = "Graph Axis Max (nits)";
    UI_TOOLTIP("Sets the maximum value shown on both graph axes.")
> = MONITOR_DEFAULT_GRAPH_AXIS_NITS;

uniform float GraphOpacity <
    ui_type = "slider";
    ui_min = 0.05; ui_max = 1.0; ui_step = 0.01;
    ui_label = "Graph Opacity";
    UI_TOOLTIP("Sets graph opacity.")
> = 0.5;

uniform bool GraphUsePQSpace <
    ui_label = "Graph PQ-Encoded Axes";
    UI_TOOLTIP("Uses PQ spacing on the graph axes while labels remain in nits.")
> = true;
#endif


// ============================================================================
// 4. INTERNAL PIPELINE LAYOUT & GPU RESOURCES
// ============================================================================

// Full-frame histogram layout. Each 16x16 group processes one 32x32 pixel tile.
#define APL_FFH_TILE_SIZE             32
#define APL_FFH_THREADS_X             16
#define APL_FFH_THREADS_Y             16
#define APL_FFH_PIXELS_X               2
#define APL_FFH_PIXELS_Y               2
#define APL_FFH_LUMA_BINS              64
#define APL_FFH_COLOR_LUMA_BINS        64
#define APL_FFH_COLOR_RATIO_BINS        4
#define APL_FFH_MAX_BINS              256
#define APL_FFH_BLOCK_W                16
#define APL_FFH_BLOCK_H                16
#define APL_FFH_AUX_X                  APL_FFH_BLOCK_W
#define APL_FFH_REDUCE_THREADS         64


// Packed value: pixel count in the upper bits and summed bin position in the lower bits.
#define APL_FFH_PACK_COUNT_SHIFT       20
#define APL_FFH_PACK_OFFSET_MASK       ((1 << APL_FFH_PACK_COUNT_SHIFT) - 1)
#define APL_FFH_PACK_OFFSET_SCALE      1023
#define APL_FFH_PACK_ONE_COUNT         (1 << APL_FFH_PACK_COUNT_SHIFT)

#define APL_FFH_TILE_COUNT_X ((BUFFER_WIDTH  + APL_FFH_TILE_SIZE - 1) / APL_FFH_TILE_SIZE)
#define APL_FFH_TILE_COUNT_Y ((BUFFER_HEIGHT + APL_FFH_TILE_SIZE - 1) / APL_FFH_TILE_SIZE)


// Persistent 16x16 histogram block for each 32-pixel-high screen row.
#define APL_FFH_ROW_HIST_TEX_W APL_FFH_BLOCK_W
#define APL_FFH_ROW_COUNT_TEX_W (APL_FFH_BLOCK_W + 1)
#define APL_FFH_ROW_TEX_H (APL_FFH_TILE_COUNT_Y * APL_FFH_BLOCK_H)


#if APL_FULLFRAME_ROLLING_PHASES < 0
    #error "APL_FULLFRAME_ROLLING_PHASES must be >= 0"
#endif

#if APL_FULLFRAME_ROLLING_PHASES > APL_FFH_TILE_COUNT_Y
    #error "APL_FULLFRAME_ROLLING_PHASES cannot exceed the number of full-frame tile rows"
#endif

#if APL_FULLFRAME_ROLLING_PHASES > 0
    #define APL_FFH_ROLLING_ROW_SLOTS ((APL_FFH_TILE_COUNT_Y + APL_FULLFRAME_ROLLING_PHASES - 1) / APL_FULLFRAME_ROLLING_PHASES)


    // Metadata stores a runtime signature and the completed row pixel count.
    #define APL_FFH_ROW_META_COUNT_BITS 20
    #define APL_FFH_ROW_META_COUNT_MASK ((1 << APL_FFH_ROW_META_COUNT_BITS) - 1)
    #if (BUFFER_WIDTH * APL_FFH_TILE_SIZE) > APL_FFH_ROW_META_COUNT_MASK
        #error "Rolling full-frame row pixel count exceeds the 20-bit metadata field"
    #endif
#else
    #define APL_FFH_ROLLING_ROW_SLOTS APL_FFH_TILE_COUNT_Y
#endif

#if (APL_FFH_THREADS_X * APL_FFH_PIXELS_X != APL_FFH_TILE_SIZE) || (APL_FFH_THREADS_Y * APL_FFH_PIXELS_Y != APL_FFH_TILE_SIZE)
    #error "Full-frame APL histogram tile/thread dimensions are inconsistent"
#endif
#if (APL_FFH_BLOCK_W * APL_FFH_BLOCK_H != APL_FFH_MAX_BINS)
    #error "Full-frame APL histogram block dimensions do not match maximum bin count"
#endif
#if (APL_FFH_COLOR_LUMA_BINS * APL_FFH_COLOR_RATIO_BINS != APL_FFH_MAX_BINS)
    #error "Color-preserving full-frame APL histogram dimensions are inconsistent"
#endif


// GPU state and histogram resources.
// Latest solved APL (r, g), history valid (b), and smoothed log gain (a).
texture TexAPL
{
    Width = 1;
    Height = 1;
    Format = RGBA32F;
};
sampler SamplerAPL
{
    Texture = TexAPL;
};
storage2D<float4> StorageAPL
{
    Texture = TexAPL;
};


// Three candidate roll-off parameter sets at gMax/3, 2*gMax/3, and gMax.
texture TexCandidateBoostParams
{
    Width = 3;
    Height = 1;
    Format = RGBA32F;
};
sampler SamplerCandidateBoostParams
{
    Texture = TexCandidateBoostParams;
    MinFilter = POINT;
    MagFilter = POINT;
    MipFilter = POINT;
};
storage2D<float4> StorageCandidateBoostParams
{
    Texture = TexCandidateBoostParams;
};


// Final boost parameters: gain, PQ range, knee, and compression span.
texture TexBoostParams
{
    Width = 1;
    Height = 1;
    Format = RGBA32F;
};
sampler SamplerBoostParams
{
    Texture = TexBoostParams;
};
storage2D<float4> StorageBoostParams
{
    Texture = TexBoostParams;
};

#if PQHDRLUT_ENABLE
texture3D PQHDRLUTTexture <
    source = PQHDRLUT_FILE;
>
{
    Width = PQHDRLUT_SIZE;
    Height = PQHDRLUT_SIZE;
    Depth = PQHDRLUT_SIZE;
    Format = RGBA32F;
};

sampler3D PQHDRLUTSampler
{
    Texture = PQHDRLUTTexture;
    AddressU = CLAMP;
    AddressV = CLAMP;
    AddressW = CLAMP;
    MagFilter = LINEAR;
    MinFilter = LINEAR;
    MipFilter = POINT;
};

#endif

texture TexAPLInstant
{
    Width = 1;
    Height = 1;
    Format = RGBA32F;
};
sampler SamplerAPLInstant
{
    Texture = TexAPLInstant;
};
storage2D<float4> StorageAPLInstant
{
    Texture = TexAPLInstant;
};

// Only lane zero of the setup pass writes this clock. Single-channel R32I
// supports typed UAV reads on D3D11.
// Slots 0..2: measurement cadence (lastMs, credit, lastRate).
// Slots 3..4: wall-clock smoothing (lastSmoothMs, deltaMs).
texture TexAPLMeasurementClock
{
    Width = 5;
    Height = 1;
    Format = R32I;
};
sampler2D<int> SamplerAPLMeasurementClock
{
    Texture = TexAPLMeasurementClock;
    MinFilter = POINT;
    MagFilter = POINT;
    MipFilter = POINT;
};
storage2D<int> StorageAPLMeasurementClock
{
    Texture = TexAPLMeasurementClock;
};

texture TexAPLPrev
{
    Width = 1;
    Height = 1;
    Format = RGBA32F;
};
sampler SamplerAPLPrev
{
    Texture = TexAPLPrev;
};
storage2D<float4> StorageAPLPrev
{
    Texture = TexAPLPrev;
};


// Exact 129-node PQ decode table used with linear filtering.
texture TexAPLFastPQNits
{
    Width = 129;
    Height = 1;
    Format = R32F;
};
sampler SamplerAPLFastPQNits
{
    Texture = TexAPLFastPQNits;
    AddressU = CLAMP;
    AddressV = CLAMP;
    MinFilter = LINEAR;
    MagFilter = LINEAR;
    MipFilter = POINT;
};
storage2D<float> StorageAPLFastPQNits
{
    Texture = TexAPLFastPQNits;
};

// Frame-built 1024-entry PQ LUTs (4 KB each: linear nits decode and fused below-knee boosted PQ).
texture TexPQFrameNits
{
    Width = 1024;
    Height = 1;
    Format = R32F;
};
sampler SamplerPQFrameNits
{
    Texture = TexPQFrameNits;
    AddressU = CLAMP;
    AddressV = CLAMP;
    MinFilter = LINEAR;
    MagFilter = LINEAR;
    MipFilter = POINT;
};
storage2D<float> StoragePQFrameNits
{
    Texture = TexPQFrameNits;
};

texture TexPQFrameBoost
{
    Width = 1024;
    Height = 1;
    Format = R32F;
};
sampler SamplerPQFrameBoost
{
    Texture = TexPQFrameBoost;
    AddressU = CLAMP;
    AddressV = CLAMP;
    MinFilter = LINEAR;
    MagFilter = LINEAR;
    MipFilter = POINT;
};
storage2D<float> StoragePQFrameBoost
{
    Texture = TexPQFrameBoost;
};


// Persistent row histograms. The count texture also stores the row maximum.
texture TexAPLRowHistCount
{
    Width = APL_FFH_ROW_COUNT_TEX_W;
    Height = APL_FFH_ROW_TEX_H;
    Format = R32I;
};
sampler2D<int> SamplerAPLRowHistCount
{
    Texture = TexAPLRowHistCount;
    MinFilter = POINT;
    MagFilter = POINT;
    MipFilter = POINT;
};
storage2D<int> StorageAPLRowHistCount
{
    Texture = TexAPLRowHistCount;
};

texture TexAPLRowHistOffset10
{
    Width = APL_FFH_ROW_HIST_TEX_W;
    Height = APL_FFH_ROW_TEX_H;
    Format = R32I;
};
sampler2D<int> SamplerAPLRowHistOffset10
{
    Texture = TexAPLRowHistOffset10;
    MinFilter = POINT;
    MagFilter = POINT;
    MipFilter = POINT;
};
storage2D<int> StorageAPLRowHistOffset10
{
    Texture = TexAPLRowHistOffset10;
};


texture TexAPLRowHistMaxNits
{
    Width = APL_FFH_ROW_HIST_TEX_W;
    Height = APL_FFH_ROW_TEX_H;
    Format = R32I;
};
sampler2D<int> SamplerAPLRowHistMaxNits
{
    Texture = TexAPLRowHistMaxNits;
    MinFilter = POINT;
    MagFilter = POINT;
    MipFilter = POINT;
};
storage2D<int> StorageAPLRowHistMaxNits
{
    Texture = TexAPLRowHistMaxNits;
};

#if APL_FULLFRAME_ROLLING_PHASES > 0


// Rolling-row validity metadata.
texture TexAPLRowMeta
{
    Width = 1;
    Height = APL_FFH_TILE_COUNT_Y;
    Format = R32I;
};
sampler2D<int> SamplerAPLRowMeta
{
    Texture = TexAPLRowMeta;
    MinFilter = POINT;
    MagFilter = POINT;
    MipFilter = POINT;
};
storage2D<int> StorageAPLRowMeta
{
    Texture = TexAPLRowMeta;
};
#endif

// Half-resolution PQ luminance ping-pong textures for edge-aware bilateral
// highlight detail recovery (Extract -> Bilateral H -> Bilateral V -> JBU Main).
#define APL_HL_WIDTH  ((BUFFER_WIDTH  + 1) / 2)
#define APL_HL_HEIGHT ((BUFFER_HEIGHT + 1) / 2)

texture TexHLPQ_A
{
    Width = APL_HL_WIDTH;
    Height = APL_HL_HEIGHT;
    Format = R16F;
};
sampler SamplerHLPQ_A
{
    Texture = TexHLPQ_A;
    AddressU = CLAMP;
    AddressV = CLAMP;
    MinFilter = POINT;
    MagFilter = POINT;
    MipFilter = POINT;
};
storage2D<float> StorageHLPQ_A
{
    Texture = TexHLPQ_A;
};

texture TexHLPQ_B
{
    Width = APL_HL_WIDTH;
    Height = APL_HL_HEIGHT;
    Format = R16F;
};
sampler SamplerHLPQ_B
{
    Texture = TexHLPQ_B;
    AddressU = CLAMP;
    AddressV = CLAMP;
    MinFilter = POINT;
    MagFilter = POINT;
    MipFilter = POINT;
};
storage2D<float> StorageHLPQ_B
{
    Texture = TexHLPQ_B;
};

// Dedicated POINT sampler for exact 1-texel BackBuffer reads (used by Main_Boost & HDR Neural Sharpening).
sampler SamplerBackBufferPoint
{
    Texture = ReShade::BackBufferTex;
    AddressU = CLAMP;
    AddressV = CLAMP;
    MinFilter = POINT;
    MagFilter = POINT;
    MipFilter = POINT;
};

#if HDR_PIPELINE_COMPILED
// 16x16 R32F previous-frame coarse luma snapshot for FrameGen-safe neural sharpen motion boost (1 KB VRAM).
texture TexNeuralMotionPrev
{
    Width = 16;
    Height = 16;
    Format = R32F;
};
storage2D<float> StorageNeuralMotionPrev
{
    Texture = TexNeuralMotionPrev;
};

// 3x1 R32I wall-clock state: [0,0]=initialized flag, [1,0]=last wall-clock ms, [2,0]=executions since last measurement.
texture TexNeuralMotionClock
{
    Width = 3;
    Height = 1;
    Format = R32I;
};
storage2D<int> StorageNeuralMotionClock
{
    Texture = TexNeuralMotionClock;
};

// 4x1 R32F motion state: [0,0]=smoothed motion [0,1], [1,0]=prev mean luma, [2,0]=panTarget, [3,0]=est ms/frame.
texture TexNeuralMotionState
{
    Width = 4;
    Height = 1;
    Format = R32F;
};
sampler SamplerNeuralMotionState
{
    Texture = TexNeuralMotionState;
    AddressU = CLAMP;
    AddressV = CLAMP;
    MinFilter = POINT;
    MagFilter = POINT;
    MipFilter = POINT;
};
storage2D<float> StorageNeuralMotionState
{
    Texture = TexNeuralMotionState;
};
#endif


#if ENABLE_APL_GRAPH


#define GRAPH_CURVE_SAMPLES 64

// Graph curve rows: remapped signal, predicted output, measured output, reference.


#define GCURVE_REMAPPED  0
#define GCURVE_CORRECTED 1
#define GCURVE_MEASURED  2
#define GCURVE_BT2390REF 3

texture TexGraphParams
{
    Width = 1;
    Height = 1;
    Format = RGBA32F;
};
sampler SamplerGraphParams
{
    Texture = TexGraphParams;
};


// Per-sample graph projection: remapped nits, predicted output, solved APL, valid flag.
texture TexGraphProjection
{
    Width  = GRAPH_CURVE_SAMPLES;
    Height = 1;
    Format = RGBA32F;
};
sampler SamplerGraphProjection
{
    Texture   = TexGraphProjection;
    MinFilter = POINT;
    MagFilter = POINT;
    MipFilter = POINT;
};


// Screen-space line segments for the four graph curves.
texture TexGraphCurves
{
    Width  = GRAPH_CURVE_SAMPLES;
    Height = 4;
    Format = RGBA32F;
};
sampler SamplerGraphCurves
{
    Texture   = TexGraphCurves;
    MinFilter = POINT;
    MagFilter = POINT;
    MipFilter = POINT;
};


#define GRAPH_LINE_COUNT 32
// Screen-space grid, tick, and identity-line segments.
texture TexGraphLines
{
    Width  = GRAPH_LINE_COUNT;
    Height = 1;
    Format = RGBA32F;
};
sampler SamplerGraphLines
{
    Texture   = TexGraphLines;
    MinFilter = POINT;
    MagFilter = POINT;
    MipFilter = POINT;
};

#endif



// ============================================================================
// 5. COLOR SCIENCE, PQ / EOTF, LUT & ROLL-OFF MATH
// ============================================================================

float GetLuma709(float3 color)
{
    return dot(color, float3(0.2126, 0.7152, 0.0722));
}

float GetLuma2020(float3 color)
{
    return dot(color, float3(0.2627, 0.6780, 0.0593));
}

// ST.2084 transfer functions.
float3 PQToLinearBT2100(float3 v)
{

    const float m1 = 0.1593017578125;
    const float m2 = 78.84375;
    const float c1 = 0.8359375;
    const float c2 = 18.8515625;
    const float c3 = 18.6875;

    float3 vp = pow(saturate(v), 1.0 / m2);
    float3 num = max(vp - c1, 0.0);
    float3 den = c2 - c3 * vp;
    return pow(num / max(den, 1e-6), 1.0 / m1);
}

float LinearToPQBT2100(float linearValue)
{

    const float m1 = 0.1593017578125;
    const float m2 = 78.84375;
    const float c1 = 0.8359375;
    const float c2 = 18.8515625;
    const float c3 = 18.6875;

    float L = saturate(linearValue);
    float Lm1 = pow(L, m1);
    float num = c1 + c2 * Lm1;
    float den = 1.0 + c3 * Lm1;
    return pow(num / max(den, 1e-6), m2);
}


float3 LinearToPQBT2100(float3 v)
{
    const float m1 = 0.1593017578125;
    const float m2 = 78.84375;
    const float c1 = 0.8359375;
    const float c2 = 18.8515625;
    const float c3 = 18.6875;

    float3 Lm1 = pow(saturate(v), m1);
    float3 num = c1 + c2 * Lm1;
    float3 den = 1.0 + c3 * Lm1;
    return pow(num / max(den, 1e-6), m2);
}


float PQToLinearScalar(float v)
{
    const float m1 = 0.1593017578125;
    const float m2 = 78.84375;
    const float c1 = 0.8359375;
    const float c2 = 18.8515625;
    const float c3 = 18.6875;

    float vp = pow(saturate(v), 1.0 / m2);
    float num = max(vp - c1, 0.0);
    float den = c2 - c3 * vp;
    return pow(num / max(den, 1e-6), 1.0 / m1); // Relative to 10000 nits.
}

float NitsToPQ(float nits)
{
    return LinearToPQBT2100(saturate(nits / 10000.0));
}

float3 PQFrameLUT_ToNits(float3 pq)
{
    float3 u = saturate(pq) * (1023.0 / 1024.0) + (0.5 / 1024.0);
    return float3(
        tex2Dlod(SamplerPQFrameNits, float4(u.r, 0.5, 0.0, 0.0)).r,
        tex2Dlod(SamplerPQFrameNits, float4(u.g, 0.5, 0.0, 0.0)).r,
        tex2Dlod(SamplerPQFrameNits, float4(u.b, 0.5, 0.0, 0.0)).r
    );
}

float3 PQFrameLUT_Boosted(float3 pq)
{
    float3 u = saturate(pq) * (1023.0 / 1024.0) + (0.5 / 1024.0);
    return float3(
        tex2Dlod(SamplerPQFrameBoost, float4(u.r, 0.5, 0.0, 0.0)).r,
        tex2Dlod(SamplerPQFrameBoost, float4(u.g, 0.5, 0.0, 0.0)).r,
        tex2Dlod(SamplerPQFrameBoost, float4(u.b, 0.5, 0.0, 0.0)).r
    );
}

static const int APL_MODE_SCRGB   = 0;
static const int APL_MODE_PQ      = 1;
static const int APL_MODE_SDR     = 2;
static const int APL_MODE_UNKNOWN = 3;

int ResolveDetectedColorSpaceMode()
{
#if BUFFER_COLOR_SPACE == 2
    return APL_MODE_SCRGB;
#elif BUFFER_COLOR_SPACE == 3
    return APL_MODE_PQ;
#elif BUFFER_COLOR_SPACE == 1
    return APL_MODE_SDR;
#else
    return APL_MODE_UNKNOWN;
#endif
}

int ResolveEffectiveAPLInputMode()
{
    return (APLInputMode == 0)
        ? APL_MODE_SCRGB
        : ((APLInputMode == 1) ? APL_MODE_PQ : ResolveDetectedColorSpaceMode());
}

bool IsShaderActiveForInputMode()
{
    return ResolveEffectiveAPLInputMode() < APL_MODE_SDR;
}

bool IsEOTFBoostActive()
{
    return EnableEOTFBoost && IsShaderActiveForInputMode();
}

bool NeedsAPLProcessing()
{
    return IsShaderActiveForInputMode() && (EnableEOTFBoost || ShowOSD);
}

// Optional PQ Rec.2020 calibration LUT.
#if PQHDRLUT_ENABLE


float3 PQHDRLUT_PQ_To_Nits(float3 pq)
{
    return PQToLinearBT2100(max(pq, 0.0)) * 10000.0;
}

float3 PQHDRLUT_Nits_To_PQ(float3 nits)
{
    return LinearToPQBT2100(max(nits, 0.0) / 10000.0);
}


float3 PQHDRLUT_Rec709_To_XYZ(float3 rgb)
{
    return float3(
        dot(rgb, float3(0.4123907993, 0.3575843394, 0.1804807884)),
        dot(rgb, float3(0.2126390059, 0.7151686788, 0.0721923154)),
        dot(rgb, float3(0.0193308187, 0.1191947798, 0.9505321522))
    );
}


float3 PQHDRLUT_XYZ_To_Rec709(float3 xyz)
{
    return float3(
        dot(xyz, float3( 3.2409699419, -1.5373831776, -0.4986107603)),
        dot(xyz, float3(-0.9692436363,  1.8759675015,  0.0415550574)),
        dot(xyz, float3( 0.0556300797, -0.2039769589,  1.0569715142))
    );
}


float3 PQHDRLUT_Rec2020_To_XYZ(float3 rgb)
{
    return float3(
        dot(rgb, float3(0.6369580483, 0.1446169036, 0.1688809752)),
        dot(rgb, float3(0.2627002120, 0.6779980715, 0.0593017165)),
        dot(rgb, float3(0.0000000000, 0.0280726930, 1.0609850577))
    );
}


float3 PQHDRLUT_XYZ_To_Rec2020(float3 xyz)
{
    return float3(
        dot(xyz, float3( 1.7166511880, -0.3556707838, -0.2533662814)),
        dot(xyz, float3(-0.6666843518,  1.6164812366,  0.0157685458)),
        dot(xyz, float3( 0.0176398574, -0.0427706133,  0.9421031212))
    );
}

int PQHDRLUT_Resolve_Input_Mode()
{
    if (PQHDRLUTInputColorSpace == 1)
        return 1;

    if (PQHDRLUTInputColorSpace == 2)
        return 2;

#if BUFFER_COLOR_SPACE == 2

    return 2;
#elif BUFFER_COLOR_SPACE == 3

    return 1;
#else

    return 1;
#endif
}

float3 PQHDRLUT_Buffer_To_PQ2020(float3 color, int mode)
{
    if (mode == 2)
    {


        // Keep signed scRGB components through the gamut conversion.
        float3 rec709_nits = color * 80.0;
        float3 xyz_nits = PQHDRLUT_Rec709_To_XYZ(rec709_nits);
        float3 rec2020_nits = PQHDRLUT_XYZ_To_Rec2020(xyz_nits);
        return PQHDRLUT_Nits_To_PQ(max(rec2020_nits, 0.0));
    }

    return max(color, 0.0);
}

float3 PQHDRLUT_PQ2020_To_Buffer(float3 pq, int mode)
{
    if (mode == 2)
    {
        float3 rec2020_nits = PQHDRLUT_PQ_To_Nits(max(pq, 0.0));
        float3 xyz_nits = PQHDRLUT_Rec2020_To_XYZ(rec2020_nits);
        float3 rec709_nits = PQHDRLUT_XYZ_To_Rec709(xyz_nits);


        // Signed scRGB components can represent colors outside Rec.709.
        return rec709_nits / 80.0;
    }

    return pq;
}

// Map normalized PQ values to texel centers for trilinear sampling.
float3 PQHDRLUT_Sample(float3 pq)
{
    float3 coordinate = saturate(pq);


    coordinate =
        (coordinate * (PQHDRLUT_SIZE - 1.0) + 0.5) /
        PQHDRLUT_SIZE;

    return tex3D(PQHDRLUTSampler, coordinate).rgb;
}


float3 PQHDRLUT_Apply(float3 color)
{
    int inputMode = PQHDRLUT_Resolve_Input_Mode();
    float3 sourcePQ = PQHDRLUT_Buffer_To_PQ2020(color, inputMode);
    float3 calibratedPQ = PQHDRLUT_Sample(sourcePQ);
    return PQHDRLUT_PQ2020_To_Buffer(calibratedPQ, inputMode);
}
#endif


// PQ-space highlight roll-off.
static const float PQ_BLACK = 7.309559025783966e-07;


float ComputeBT2390ShapedKneeStart(float maxLum, float shapeControl)
{
    float standardKneeStart = saturate(1.5 * maxLum - 0.5);


    if (abs(shapeControl - 1.0) <= 1e-4)
        return standardKneeStart;

    float safeShapeControl = max(shapeControl, 1e-4);
    float shapeBias = log2(safeShapeControl);

    if (shapeBias > 0.0)
    {
        float hardT = saturate(shapeBias * 0.5);
        float aggressiveKneeStart = standardKneeStart * 0.15;
        return saturate(lerp(standardKneeStart, aggressiveKneeStart, hardT));
    }

    if (shapeBias < 0.0)
    {
        float softT = saturate(-shapeBias * 0.5);
        float softerKneeStart = standardKneeStart + (maxLum - standardKneeStart) * 0.85;
        return min(lerp(standardKneeStart, softerKneeStart, softT), maxLum - 1e-6);
    }

    return standardKneeStart;
}

#if ENABLE_APL_GRAPH
float ApplyBT2390EETFToPQWithShape(float inputPQ, float sourcePeakNits, float targetPeakNits, float shapeControl)
{
    float safeSourcePeakNits = max(sourcePeakNits, 1e-4);
    float safeTargetPeakNits = max(targetPeakNits, 0.0);

    if (safeTargetPeakNits <= 0.0)
        return PQ_BLACK;

    if (safeTargetPeakNits >= safeSourcePeakNits - 1e-4)
        return saturate(inputPQ);

    float sourceBlackPQ = PQ_BLACK;
    float sourceWhitePQ = max(NitsToPQ(safeSourcePeakNits), sourceBlackPQ + 1e-6);
    float targetWhitePQ = min(NitsToPQ(safeTargetPeakNits), sourceWhitePQ - 1e-6);

    float pqRange = max(sourceWhitePQ - sourceBlackPQ, 1e-6);
    float e1 = saturate((saturate(inputPQ) - sourceBlackPQ) / pqRange);
    float maxLum = saturate((targetWhitePQ - sourceBlackPQ) / pqRange);

    if (maxLum >= 1.0 - 1e-6)
        return saturate(inputPQ);

    float kneeStart = ComputeBT2390ShapedKneeStart(maxLum, shapeControl);
    float e2 = e1;

    if (e1 >= kneeStart)
    {
        float shoulderSpan = max(1.0 - kneeStart, 1e-6);
        float compressionSpan = max(maxLum - kneeStart, 1e-6);
        float u = saturate((e1 - kneeStart) / shoulderSpan);
        float shoulderPower = max(shoulderSpan / compressionSpan, 1.0);

        e2 = kneeStart + compressionSpan * (1.0 - pow(1.0 - u, shoulderPower));
    }


    return saturate(e2 * pqRange + sourceBlackPQ);
}

float ApplyBT2390EETFToNitsWithShape(float inputNits, float sourcePeakNits, float targetPeakNits, float shapeExponent)
{
    float safeInputNits = max(inputNits, 0.0);
    float outputPQ = ApplyBT2390EETFToPQWithShape(NitsToPQ(safeInputNits), sourcePeakNits, targetPeakNits, shapeExponent);
    return max(PQToLinearScalar(outputPQ) * 10000.0, 0.0);
}

float ApplyBT2390EETFToNits(float inputNits, float sourcePeakNits, float targetPeakNits)
{
    return ApplyBT2390EETFToNitsWithShape(inputNits, sourcePeakNits, targetPeakNits, 1.0);
}

float GetDigit(int digit, float2 uv)
{
    if (uv.x < 0.0 || uv.x > 1.0 || uv.y < 0.0 || uv.y > 1.0)
        return 0.0;

    int patterns[10] = { 31599, 9362, 29671, 29391, 23497, 31183, 31215, 29257, 31727, 31695 };
    int num = patterns[clamp(digit, 0, 9)];
    int x = int(uv.x * 3.0);
    int y = int((1.0 - uv.y) * 5.0);

    return (num >> (x + y * 3)) & 1;
}
#endif


float Remap01(float x, float a, float b)
{
    return saturate((x - a) / max(b - a, 1e-6));
}

float SegmentLerp(float x, float x0, float y0, float x1, float y1)
{
    return lerp(y0, y1, Remap01(x, x0, x1));
}


int FindCompAPLIndex(float aplPct)
{

    int idx = 0;
    [unroll]
    for (int i = 0; i < COMP_APL_COUNT - 1; ++i)
        idx += int(step(COMP_APL_POINTS[i + 1], aplPct));
    return min(idx, COMP_APL_COUNT - 2);
}

int FindGraphAPLIndex(float aplPct)
{
    int idx = 0;
    [unroll]
    for (int i = 0; i < GRAPH_APL_COUNT - 1; ++i)
        idx += int(step(GRAPH_APL_POINTS[i + 1], aplPct));
    return min(idx, GRAPH_APL_COUNT - 2);
}

float ApplyCompensationFreezeAPL(float aplPct)
{
    float freezeAPL = CompensationFreezeAPLPercent;
    if (freezeAPL > 0.0)
        aplPct = min(aplPct, freezeAPL);

    return aplPct;
}

int FindCompAPLIndexAlt(float aplPct)
{
    int idx = 0;
    [unroll]
    for (int i = 0; i < COMP_APL_COUNT - 1; ++i)
        idx += int(step(COMP_APL_POINTS_ALT[i + 1], aplPct));
    return min(idx, COMP_APL_COUNT - 2);
}

float LookupMeasuredComp1D(float aplPct)
{
    float lookupAPL = ApplyCompensationFreezeAPL(aplPct);

    if (CompensationTableSelect == 1)
    {
        float altAPL = clamp(lookupAPL, COMP_APL_POINTS_ALT[0], COMP_APL_POINTS_ALT[COMP_APL_COUNT - 1]);
        int b0 = FindCompAPLIndexAlt(altAPL);
        int b1 = min(b0 + 1, COMP_APL_COUNT - 1);

        return SegmentLerp(
            altAPL,
            COMP_APL_POINTS_ALT[b0], COMP_APL_1D_ALT[b0],
            COMP_APL_POINTS_ALT[b1], COMP_APL_1D_ALT[b1]
        );
    }

    float clampedAPL = clamp(lookupAPL, COMP_APL_POINTS[0], COMP_APL_POINTS[COMP_APL_COUNT - 1]);
    int a0 = FindCompAPLIndex(clampedAPL);
    int a1 = min(a0 + 1, COMP_APL_COUNT - 1);

    return SegmentLerp(
        clampedAPL,
        COMP_APL_POINTS[a0], COMP_APL_1D[a0],
        COMP_APL_POINTS[a1], COMP_APL_1D[a1]
    );
}

#if PER_APL_BOOST_STRENGTH_ENABLE
float GetPerAPLBoostStrengthAtIndex(int idx)
{
    if (idx == 0) return APLBoostStrength03;
    if (idx == 1) return APLBoostStrength05;
    if (idx == 2) return APLBoostStrength07;
    if (idx == 3) return APLBoostStrength10;
    if (idx == 4) return APLBoostStrength14;
    if (idx == 5) return APLBoostStrength18;
    if (idx == 6) return APLBoostStrength22;
    if (idx == 7) return APLBoostStrength25;
    if (idx == 8) return APLBoostStrength35;
    return APLBoostStrength50;
}

float LookupPerAPLBoostStrength(float aplPct)
{
    if (!EnablePerAPLBoostStrength)
        return MaxAPLBoostStrength;

    float clampedAPL = clamp(aplPct, GRAPH_APL_POINTS[0], GRAPH_APL_POINTS[GRAPH_APL_COUNT - 1]);
    int a0 = FindGraphAPLIndex(clampedAPL);
    int a1 = min(a0 + 1, GRAPH_APL_COUNT - 1);

    return SegmentLerp(
        clampedAPL,
        GRAPH_APL_POINTS[a0], GetPerAPLBoostStrengthAtIndex(a0),
        GRAPH_APL_POINTS[a1], GetPerAPLBoostStrengthAtIndex(a1)
    );
}
#endif

float ComputeTemporalBlendFactor(float smoothingSeconds, float elapsedMs)
{
    if (smoothingSeconds <= 1e-6)
        return 1.0;

    float dtSeconds = max(elapsedMs, 0.0) * 0.001;
    return saturate(1.0 - exp(-dtSeconds / max(smoothingSeconds, 1e-6)));
}


float ComputeSceneBoostStrength(float currentAPL)
{
#if PER_APL_BOOST_STRENGTH_ENABLE
    float aplPct = saturate(currentAPL) * 100.0;
    float boostStrength = LookupPerAPLBoostStrength(aplPct);
#else
    float boostStrength = MaxAPLBoostStrength;
#endif
    return max(boostStrength, 0.0);
}


// Low-APL lift taper: full lift from 0% APL up to HOLD_RATIO * cutoff, then a smoothstep fade
// to exactly 0 at the cutoff (zero slope at both ends, so no gain jump or kink).
// With a 3% cutoff: 100% lift up to 1%, 50% at 2%, 0% at 3%.
static const float LOW_APL_LIFT_HOLD_RATIO = 0.33;

// APL-independent dim-scene lift: gain multiplier = 1 + (lift - 1) * fade.
float ComputeLowAPLLiftLog2(float currentAPL)
{
#if !ENABLE_LOW_APL_LIFT
    return 0.0;
#else
    if (LowAPLLift <= 1.0001)
        return 0.0;

    float aplPct = saturate(currentAPL) * 100.0;
    float cutoff = max(LowAPLLiftCutoffPercent, 0.5);
    if (aplPct >= cutoff)
        return 0.0;

    float holdAPL = cutoff * LOW_APL_LIFT_HOLD_RATIO;
    float t = saturate((aplPct - holdAPL) / max(cutoff - holdAPL, 1e-4));
    float fade = 1.0 - t * t * (3.0 - 2.0 * t);
    return log2(1.0 + (LowAPLLift - 1.0) * fade);
#endif
}

float ComputeSceneLogGainFromMeasuredComp(float measuredComp, float currentAPL)
{
    float safeMeasuredComp = max(measuredComp, 1.0);
    return log2(safeMeasuredComp) * ComputeSceneBoostStrength(currentAPL)
         + ComputeLowAPLLiftLog2(currentAPL);
}

float ComputeSceneLogGainFromAPL(float currentAPL)
{
    float aplPct = saturate(currentAPL) * 100.0;
    float measuredComp = max(LookupMeasuredComp1D(aplPct), 1.0);
    return ComputeSceneLogGainFromMeasuredComp(measuredComp, currentAPL);
}


// Upper bound for the closed-loop gain search.
float ComputeCandidateMaxLogGain()
{
    float maxComp = max(LookupMeasuredComp1D(COMP_APL_POINTS[COMP_APL_COUNT - 1]), 1.0);
    float maxStrength = MaxAPLBoostStrength;

#if PER_APL_BOOST_STRENGTH_ENABLE
    if (EnablePerAPLBoostStrength)
    {
        maxStrength = 0.0;
        [unroll]
        for (int j = 0; j < GRAPH_APL_COUNT; ++j)
            maxStrength = max(maxStrength, GetPerAPLBoostStrengthAtIndex(j));
    }
#endif

    float liftLog2 = 0.0;
#if ENABLE_LOW_APL_LIFT
    liftLog2 = log2(max(LowAPLLift, 1.0));
#endif
    return max(log2(maxComp) * max(maxStrength, 0.0) + liftLog2, 0.0);
}


float ComputeRollOffAnchorBoostedNitsFromSceneLogGain(float sceneLogGain)
{
    float rollOffEndNits = max(BoostRollOff, 0.0);

    if (rollOffEndNits <= 0.0)
        return 0.0;

    float referenceInputNits = max(rollOffEndNits, 1e-4);
    return referenceInputNits * exp2(sceneLogGain);
}


// Build scene-uniform gain and roll-off parameters.
float4 ComputeBoostRolloffParamsFromSceneLogGain(float sceneLogGain)
{
    if (sceneLogGain <= 1e-6)
        return float4(1.0, 0.0, 1.0, 0.0);

    float sceneGain = exp2(sceneLogGain);
    float rollOffEndNits = max(BoostRollOff, 0.0);
    float anchorBoostedNits = ComputeRollOffAnchorBoostedNitsFromSceneLogGain(sceneLogGain);

    if (rollOffEndNits <= 0.0)
        return float4(sceneGain, 0.0, 1.0, 0.0);

    float sourcePeakNits = max(anchorBoostedNits, rollOffEndNits + 1e-4);
    float sourceWhitePQ = max(NitsToPQ(sourcePeakNits), PQ_BLACK + 1e-6);
    float targetWhitePQ = min(NitsToPQ(rollOffEndNits), sourceWhitePQ - 1e-6);

    float pqRange = max(sourceWhitePQ - PQ_BLACK, 1e-6);
    float maxLum = saturate((targetWhitePQ - PQ_BLACK) / pqRange);

    if (maxLum >= 1.0 - 1e-6)
        return float4(sceneGain, 0.0, 1.0, 0.0);

    float kneeStart = ComputeBT2390ShapedKneeStart(maxLum, BoostRollOffShape);
    float compressionSpan = max(maxLum - kneeStart, 1e-6);

    return float4(sceneGain, pqRange, kneeStart, compressionSpan);
}

float4 LoadCandidateBoostParams(int candidateIndex)
{
    int idx = clamp(candidateIndex, 1, 3);
    float u = (float(idx) - 0.5) / 3.0;
    return tex2Dlod(SamplerCandidateBoostParams, float4(u, 0.5, 0.0, 0.0));
}

// Apply roll-off only to added boost; source luminance is preserved.
float ApplyBT2390EETFToNitsWithPrecomputedParams(float inputNits, float4 boostParams)
{
    float safeInputNits = max(inputNits, 0.0);
    float pqRange = boostParams.g;

    if (pqRange <= 0.0)
        return safeInputNits;

    float inputPQ = NitsToPQ(safeInputNits);
    float kneeStart = saturate(boostParams.b);
    float e1 = saturate((inputPQ - PQ_BLACK) / pqRange);


    if (e1 < kneeStart)
        return safeInputNits;

    float shoulderSpan = max(1.0 - kneeStart, 1e-6);
    float compressionSpan = max(boostParams.a, 1e-6);
    float u = saturate((e1 - kneeStart) / shoulderSpan);
    float shoulderPower = max(shoulderSpan / compressionSpan, 1.0);
    float e2 = kneeStart + compressionSpan * (1.0 - pow(1.0 - u, shoulderPower));
    float outputPQ = saturate(e2 * pqRange + PQ_BLACK);

    return max(PQToLinearScalar(outputPQ) * 10000.0, 0.0);
}

float ComputeBoostedLumaNitsFromPrecomputedParams(float inputLumaNits, float4 boostParams)
{

    float safeInputLumaNits = max(inputLumaNits, 0.0);
    float fullyBoostedNits = safeInputLumaNits * max(boostParams.r, 0.0);

    if (boostParams.g <= 0.0)
        return fullyBoostedNits;

    return max(ApplyBT2390EETFToNitsWithPrecomputedParams(fullyBoostedNits, boostParams), safeInputLumaNits);
}

// 4-tap Joint Bilateral Upsample from half-res base PQ layer (halo-free at full-res edges).
float SampleHighlightBasePQ(int2 pixelCoord, float origPQ)
{
    float2 fh = float2(pixelCoord) * 0.5;
    float2 p0 = clamp(floor(fh), 0.0.xx, float2(APL_HL_WIDTH - 1, APL_HL_HEIGHT - 1));
    float2 f = saturate(fh - p0);

    // GatherRed order: .x=(p0.x, p0.y+1), .y=(p0.x+1, p0.y+1), .z=(p0.x+1, p0.y), .w=(p0.x, p0.y).
    float2 gatherUV = (p0 + 1.0) / float2(APL_HL_WIDTH, APL_HL_HEIGHT);
    float4 s = tex2DgatherR(SamplerHLPQ_A, gatherUV);

    float sigmaR = max(HIGHLIGHT_DETAIL_EDGE_SIGMA, 0.005);
    float inv2R2Log2 = 0.72134752 / (sigmaR * sigmaR);
    float4 d = s - origPQ.xxxx;
    float4 bw = float4(
        (1.0 - f.x) * f.y,
        f.x * f.y,
        f.x * (1.0 - f.y),
        (1.0 - f.x) * (1.0 - f.y)
    );
    float4 w = bw * exp2(-(d * d) * inv2R2Log2);
    float sumW = dot(w, 1.0.xxxx);
    return (sumW > 1e-6) ? (dot(s, w) / sumW) : origPQ;
}

bool IsHighlightDetailActive(float4 boostParams)
{
    return IsEOTFBoostActive()
        && EnableHighlightDetailRecovery
        && (HIGHLIGHT_DETAIL_RECOVERY > 1e-4)
        && (BoostRollOff > 0.0)
        && (boostParams.r > 1.000001)
        && (boostParams.g > 0.0);
}

// Compute boosted luminance with edge-aware local highlight detail recovery
// gated strictly by the analytical BT.2390 roll-off compression (1 - slope).
// Subtracts the applied neural sharpening residual (sharpenDeltaPQ) from origPQ
// so JBU sampling and detailPQ match the pre-sharpen bilateral base layer with
// zero extra texture fetches or pow() calls.
float ComputeBoostedLumaNitsWithHighlightDetail(float inputLumaNits, float sharpenDeltaPQ, float4 boostParams, float boostedKneeNits, int2 pixelCoord, float4 rolloffMeta)
{
    float safeInputLumaNits = max(inputLumaNits, 0.0);
    float fullyBoostedNits = safeInputLumaNits * max(boostParams.r, 0.0);
    float pqRange = boostParams.g;

    if (pqRange <= 0.0 || fullyBoostedNits <= boostedKneeNits)
        return fullyBoostedNits;

    float fullyBoostedPQ = NitsToPQ(fullyBoostedNits);
    float kneeStart = rolloffMeta.x;
    float e1 = saturate((fullyBoostedPQ - PQ_BLACK) / pqRange);

    if (e1 < kneeStart)
        return fullyBoostedNits;

    float shoulderSpan = rolloffMeta.y;
    float compressionSpan = rolloffMeta.z;
    float u = saturate((e1 - kneeStart) / shoulderSpan);
    float shoulderPower = rolloffMeta.w;
    float oneMinusU = max(1.0 - u, 0.0);

    // Exact analytical derivative de2/de1 = (1 - u)^(shoulderPower - 1),
    // and (1 - u)^shoulderPower = (1 - u) * slope.
    float slope = pow(oneMinusU, max(shoulderPower - 1.0, 0.0));
    float e2 = kneeStart + compressionSpan * (1.0 - oneMinusU * slope);
    float rolledOffPQ = saturate(e2 * pqRange + PQ_BLACK);

    if (!IsHighlightDetailActive(boostParams))
        return max(PQToLinearScalar(rolledOffPQ) * 10000.0, safeInputLumaNits);

    float origPQ = NitsToPQ(safeInputLumaNits);
    if (rolledOffPQ <= origPQ)
        return safeInputLumaNits;

    float compression = saturate(1.0 - slope);
    if (compression > 1e-4)
    {
        float guidePQ = saturate(origPQ - sharpenDeltaPQ);
        float basePQ = SampleHighlightBasePQ(pixelCoord, guidePQ);
        float detailPQ = clamp(guidePQ - basePQ, -0.06, 0.06);

        float rollOffCeilingPQ = saturate((kneeStart + compressionSpan) * pqRange + PQ_BLACK);
        float ceilingPQ = max(origPQ, rollOffCeilingPQ);
        rolledOffPQ = clamp(rolledOffPQ + HIGHLIGHT_DETAIL_RECOVERY * compression * detailPQ, origPQ, ceilingPQ);
    }

    return max(PQToLinearScalar(rolledOffPQ) * 10000.0, safeInputLumaNits);
}

float Max3(float3 v)
{
    return max(max(v.r, v.g), v.b);
}

// Compute channel headroom for ratio-preserving boost.
float ComputeMaxHuePreservingScale(float3 rgb, float channelLimit)
{
    float maxChannel = Max3(rgb);

    if (maxChannel <= 1e-6)
        return 1.0;

    return max(channelLimit / maxChannel, 0.0);
}

float SoftLimitBoostScaleFull(float desiredScale, float maxScale, float kneeFraction)
{
    // The limiter only removes added gain.
    float safeDesired = max(desiredScale, 1.0);
    float safeMax = max(maxScale, 1.0);

    if (safeDesired <= 1.0 || safeMax <= 1.0 + 1e-6)
        return 1.0;

    float kneeStart = lerp(1.0, safeMax, saturate(kneeFraction));

    if (safeDesired <= kneeStart)
        return safeDesired;

    float span = max(safeMax - kneeStart, 1e-6);
    float x = (safeDesired - kneeStart) / span;

    return min(kneeStart + span * (x / (1.0 + x)), safeMax);
}

// Blends between the unlimited and fully limited boost by the Preserve Color percentage.
float SoftLimitBoostScale(float desiredScale, float maxScale, float kneeFraction)
{
    float limited = SoftLimitBoostScaleFull(desiredScale, maxScale, kneeFraction);
    return lerp(max(desiredScale, 1.0), limited, saturate(ColorPreservingBoostPercent * 0.01));
}

// C(t) = neutral + t * (RGB - neutral). D is X + 15Y + 3Z, normalized
// to one on unit white. Along this line the u'v' radius multiplier is
// s = t*r / (1 + t*(r-1)), where r = D(pixel) / D(neutral).
float HDRSaturationRayScale(float3 rec2020, float neutral, float channelLimit)
{
    if (neutral <= 0.0)
        return 1.0;

    float requested = float(HDRSaturationPercent) * 0.01;
    if (requested == 0.0)
        return 0.0;

    const float3 dWeights = float3(0.23819074, 0.54110764, 0.22070162);
    float ratio = dot(rec2020, dWeights) / neutral;
    if (ratio <= 0.0)
        return 1.0;

    if (requested > 1.0)
    {
        float low = min(rec2020.r, min(rec2020.g, rec2020.b));
        float high = Max3(rec2020);
        if (low <= 0.0 || high >= channelLimit || neutral >= channelLimit)
            return 1.0;

        // Inverse distance to the first intersection with the RGB cube.
        // This stays bounded even when the color is nearly gray.
        float invBoundary = max((neutral - low) / neutral,
                                (high - neutral) / (channelLimit - neutral));
        float roomNumerator = 1.0 - invBoundary;
        float roomDenominator = invBoundary + (ratio - 1.0);
        float extra = requested - 1.0;

        // u'v' headroom is roomNumerator / roomDenominator. Compare before
        // dividing so near-neutral pixels never require a huge boundary scale.
        if (extra * roomDenominator > 0.75 * roomNumerator)
        {
            float room = roomNumerator / roomDenominator;
            float knee = 0.75 * room;
            float tail = 0.25 * room;
            float beyond = extra - knee;
            requested = 1.0 + knee + tail * (beyond / (tail + beyond));
        }
    }

    return requested / (requested + (1.0 - requested) * ratio);
}

float HDRSaturationLimitNits()
{
    return (BoostRollOff > 0.0) ? clamp(BoostRollOff, 1.0, 10000.0) : 10000.0;
}

float3 HDRSaturationRec709ToRec2020(float3 color)
{
    // D65 Rec.709 -> D65 Rec.2020. Centering on green maps equal RGB exactly
    // and keeps signed scRGB values until after the primaries conversion.
    return color.ggg + (color.r - color.g) * float3(0.62740390, 0.06909729, 0.01639144)
                     + (color.b - color.g) * float3(0.04331307, 0.01136232, 0.89559525);
}

float3 HDRSaturationLinearRGB(float3 color, bool isPQLinear)
{
    if (color.r == color.g && color.g == color.b)
        return color;

    float3 rec2020 = isPQLinear ? color : HDRSaturationRec709ToRec2020(color);
    float neutral = isPQLinear ? GetLuma2020(color) : GetLuma709(color);
    float limit = HDRSaturationLimitNits();
    if (!isPQLinear)
        limit /= SIGNAL_REFERENCE_NITS;

    float rayScale = HDRSaturationRayScale(rec2020, neutral, limit);
    if (rayScale == 1.0)
        return color;

    // A D65-neutral ray has the same affine parameter in both linear RGB
    // spaces, so the signed scRGB path needs no inverse matrix.
    return neutral.xxx + rayScale * (color - neutral.xxx);
}

float3 HDRSaturationBuffer(float3 color)
{
    if (HDRSaturationPercent == 100)
        return color;

    if (ResolveEffectiveAPLInputMode() != APL_MODE_PQ)
        return HDRSaturationLinearRGB(color, false);

    float3 nits = PQFrameLUT_ToNits(color);
    float3 adjusted = HDRSaturationLinearRGB(nits, true);
    if (all(adjusted == nits))
        return color;

    return LinearToPQBT2100(adjusted / 10000.0);
}

float3 ApplyNearBlackLift(float3 color)
{
#if !ENABLE_NEAR_BLACK_LIFT
    return color;
#else
    if (!IsNearBlackLiftActive())
        return color;

    float rangeNits = max(NearBlackLiftRangeNits, 0.1);

    if (ResolveEffectiveAPLInputMode() == APL_MODE_PQ)
    {
        float3 nits = PQToLinearBT2100(saturate(color)) * 10000.0;
        float luma = max(GetLuma2020(nits), 0.0);
        if (luma <= 1e-6)
            return color;

        float t = saturate(luma / rangeNits);
        float taper = (1.0 - t) * (1.0 - t);
        float liftScale = (luma + NearBlackLiftNits * taper) / luma;
        return LinearToPQBT2100(saturate(max(nits * liftScale, 0.0) / 10000.0));
    }

    float lumaNits = max(GetLuma709(color) * SIGNAL_REFERENCE_NITS, 0.0);
    if (lumaNits <= 1e-6)
        return color;

    float t = saturate(lumaNits / rangeNits);
    float taper = (1.0 - t) * (1.0 - t);
    float liftScale = (lumaNits + NearBlackLiftNits * taper) / lumaNits;
    return color * liftScale;
#endif
}

float3 ApplyBoostAndHDRSaturation(float3 color, float sharpenDeltaPQ, float4 boostParams, float boostedKneeNits, float sourceKneePQ, int2 pixelCoord, float4 rolloffMeta)
{
    float3 result = color;

    if (boostParams.r <= 1.000001 && boostParams.g <= 0.0)
    {
        result = HDRSaturationBuffer(color);
    }
    else if (ResolveEffectiveAPLInputMode() == APL_MODE_PQ)
    {
        float3 satColor = saturate(color);
        if (HDRSaturationPercent == 100 && !IsColorPreserveEnabled() && (boostParams.g <= 0.0 || Max3(satColor) <= sourceKneePQ))
        {
            result = PQFrameLUT_Boosted(satColor);
        }
        else
        {
            float3 linearColorNits = PQFrameLUT_ToNits(satColor);
            float originalLumaNits = max(GetLuma2020(linearColorNits), 0.0);

            if (originalLumaNits <= 1e-6)
            {
                result = HDRSaturationBuffer(color);
            }
            else
            {
                float boostedLumaNits = ComputeBoostedLumaNitsWithHighlightDetail(originalLumaNits, sharpenDeltaPQ, boostParams, boostedKneeNits, pixelCoord, rolloffMeta);
                float colorScale = boostedLumaNits / originalLumaNits;

                if (IsColorPreserveEnabled())
                {
                    float outputChannelLimitNits = (BoostRollOff > 0.0) ? clamp(BoostRollOff, 1.0, 10000.0) : 10000.0;
                    float maxHuePreservingScale = ComputeMaxHuePreservingScale(linearColorNits, outputChannelLimitNits);
                    colorScale = SoftLimitBoostScale(colorScale, maxHuePreservingScale, COLOR_PRESERVING_BOOST_KNEE);
                }

                float3 boostedColorNits = linearColorNits * colorScale;

                // Clamp boosted PQ luminance to [0, 10000] nits before adjusting chroma.
                if (HDRSaturationPercent != 100)
                    boostedColorNits = HDRSaturationLinearRGB(clamp(boostedColorNits, 0.0, 10000.0), true);

                result = LinearToPQBT2100(saturate(max(boostedColorNits, 0.0) / 10000.0));
            }
        }
    }
    else
    {
        float3 linearColor = color;
        float originalLumaNits = max(GetLuma709(linearColor) * SIGNAL_REFERENCE_NITS, 0.0);

        if (originalLumaNits <= 1e-6)
        {
            result = HDRSaturationBuffer(color);
        }
        else
        {
            float boostedLumaNits = ComputeBoostedLumaNitsWithHighlightDetail(originalLumaNits, sharpenDeltaPQ, boostParams, boostedKneeNits, pixelCoord, rolloffMeta);
            float colorScale = boostedLumaNits / originalLumaNits;

            if (IsColorPreserveEnabled())
            {
                float outputChannelLimit = ((BoostRollOff > 0.0) ? clamp(BoostRollOff, 1.0, 10000.0) : 10000.0) / max(SIGNAL_REFERENCE_NITS, 1.0);
                // Preserve signed scRGB through conversion before checking Rec.2020 channel headroom.
                float3 rec2020Color = HDRSaturationRec709ToRec2020(linearColor);
                float maxHuePreservingScale = ComputeMaxHuePreservingScale(rec2020Color, outputChannelLimit);
                colorScale = SoftLimitBoostScale(colorScale, maxHuePreservingScale, COLOR_PRESERVING_BOOST_KNEE);
            }

            result = HDRSaturationBuffer(linearColor * colorScale);
        }
    }

    return result;
}


// Scalar response used by live APL analysis and graph simulation.
float ComputePostBoostNitsForSample(float lumaNits, float maxChannelNits, float4 boostParams)
{
    if (lumaNits <= 1e-6)
        return 0.0;

    float boostedLumaNits = ComputeBoostedLumaNitsFromPrecomputedParams(lumaNits, boostParams);

    if (IsColorPreserveEnabled() && maxChannelNits > 1e-6)
    {

        float outputChannelLimitNits = (BoostRollOff > 0.0) ? clamp(BoostRollOff, 1.0, 10000.0) : 10000.0;
        float maxHuePreservingScale = max(outputChannelLimitNits / maxChannelNits, 0.0);
        float colorScale = SoftLimitBoostScale(boostedLumaNits / lumaNits, maxHuePreservingScale, COLOR_PRESERVING_BOOST_KNEE);
        boostedLumaNits = lumaNits * colorScale;
    }

    return boostedLumaNits;
}


float ComputePostBoostMetricForSample(float lumaNits, float maxChannelNits, float4 boostParams)
{
    return saturate(
        ComputePostBoostNitsForSample(lumaNits, maxChannelNits, boostParams) /
        max(APLReferenceWhiteNits, 1.0)
    );
}


// Interpolate APL response at four log-gain nodes.
float EvaluateDisplayAPLResponseFromLogNodes(float4 logA, float logGain, float gainToNodeScale)
{
    float t = clamp(logGain * gainToNodeScale, 0.0, 3.0);
    float logEst;

    if (t <= 1.0)
        logEst = lerp(logA.x, logA.y, t);
    else if (t <= 2.0)
        logEst = lerp(logA.y, logA.z, t - 1.0);
    else
        logEst = lerp(logA.z, logA.w, t - 2.0);

    return saturate(exp2(logEst));
}


// Solve gain = compensation(APL response) with ten bisection steps.
float SolveClosedLoopDisplayAPLFromResponseNodes(float rawAPL, float3 responseNodes, float gMax)
{
    float safeRawAPL = saturate(rawAPL);

    if (safeRawAPL <= 1e-6)
        return 0.0;

    if (gMax <= 1e-6)
        return safeRawAPL;


    float4 logA = log2(max(float4(safeRawAPL, responseNodes), 1e-6));
    float gainToNodeScale = 3.0 / gMax;

    float lo = 0.0;
    float hi = gMax;

    float aplLo = safeRawAPL;           // A(0)
    float fLo = clamp(ComputeSceneLogGainFromAPL(aplLo), 0.0, gMax);


    if (fLo <= 1e-6)
        return aplLo;

    float aplHi = saturate(responseNodes.z); // A(gMax)
    float fHi = clamp(ComputeSceneLogGainFromAPL(aplHi), 0.0, gMax) - gMax;

    if (fHi >= -1e-6)
        return aplHi;


    [loop]
    for (int i = 0; i < 10; ++i)
    {
        float mid = 0.5 * (lo + hi);
        float aplMid = EvaluateDisplayAPLResponseFromLogNodes(logA, mid, gainToNodeScale);
        float fMid = clamp(ComputeSceneLogGainFromAPL(aplMid), 0.0, gMax) - mid;

        if (fMid > 0.0)
            lo = mid;
        else
            hi = mid;
    }

    float solvedGain = 0.5 * (lo + hi);
    return EvaluateDisplayAPLResponseFromLogNodes(logA, solvedGain, gainToNodeScale);
}


float SolveUniformSceneDisplayAPL(float rawAPL)
{
    float safeRawAPL = saturate(rawAPL);

    if (safeRawAPL <= 1e-6 || !EnableEOTFBoost)
        return safeRawAPL;

    float gMax = ComputeCandidateMaxLogGain();

    if (gMax <= 1e-6)
        return safeRawAPL;

    float representativeNits = safeRawAPL * max(APLReferenceWhiteNits, 1.0);
    float3 responseNodes;

    [unroll]
    for (int k = 1; k <= 3; ++k)
    {
        responseNodes[k - 1] = ComputePostBoostMetricForSample(
            representativeNits,
            representativeNits,
            LoadCandidateBoostParams(k)
        );
    }

    return SolveClosedLoopDisplayAPLFromResponseNodes(safeRawAPL, responseNodes, gMax);
}


// ============================================================================
// 6. OPTIONAL DEBUG GRAPH SIMULATION & RENDERING
// ============================================================================

#if ENABLE_APL_GRAPH
static const int GRAPH_WINDOW_MODE_50  = 1;
static const int GRAPH_WINDOW_MODE_25  = 2;
static const int GRAPH_WINDOW_MODE_15  = 3;
static const int GRAPH_WINDOW_MODE_10  = 4;

int FindFullFieldWindowInputIndex(float inputNits)
{
    [loop]
    for (int i = 0; i < FULLFIELD_100_COUNT - 1; ++i)
    {
        if (inputNits < FULLFIELD_100_INPUT_NITS[i + 1])
            return i;
    }

    return FULLFIELD_100_COUNT - 2;
}

int GetFullFieldWindowCountByMode(int mode)
{
    switch (mode)
    {
        case GRAPH_WINDOW_MODE_10: return FULLFIELD_10_COUNT;
        case GRAPH_WINDOW_MODE_15: return FULLFIELD_15_COUNT;
        case GRAPH_WINDOW_MODE_25: return FULLFIELD_25_COUNT;
        case GRAPH_WINDOW_MODE_50: return FULLFIELD_50_COUNT;
        default:                   return FULLFIELD_100_COUNT;
    }
}

float GetFullFieldWindowScaleByMode(int mode)
{
    switch (mode)
    {
        case GRAPH_WINDOW_MODE_10: return 0.10;
        case GRAPH_WINDOW_MODE_15: return 0.15;
        case GRAPH_WINDOW_MODE_25: return 0.25;
        case GRAPH_WINDOW_MODE_50: return 0.50;
        default:                   return 1.00;
    }
}

float GetFullFieldMeasuredNitsByModeAndIndex(int mode, int idx)
{
    switch (mode)
    {
        case GRAPH_WINDOW_MODE_10: return FULLFIELD_10_MEASURED_NITS[idx];
        case GRAPH_WINDOW_MODE_15: return FULLFIELD_15_MEASURED_NITS[idx];
        case GRAPH_WINDOW_MODE_25: return FULLFIELD_25_MEASURED_NITS[idx];
        case GRAPH_WINDOW_MODE_50: return FULLFIELD_50_MEASURED_NITS[idx];
        default:                   return FULLFIELD_100_MEASURED_NITS[idx];
    }
}

float SampleMeasuredOutputNitsFullFieldByMode(int mode, float targetNits)
{
    float clampedNits = clamp(targetNits, FULLFIELD_100_INPUT_NITS[0], FULLFIELD_100_INPUT_NITS[FULLFIELD_100_COUNT - 1]);
    int i0 = FindFullFieldWindowInputIndex(clampedNits);
    int i1 = min(i0 + 1, GetFullFieldWindowCountByMode(mode) - 1);

    return SegmentLerp(
        clampedNits,
        FULLFIELD_100_INPUT_NITS[i0], GetFullFieldMeasuredNitsByModeAndIndex(mode, i0),
        FULLFIELD_100_INPUT_NITS[i1], GetFullFieldMeasuredNitsByModeAndIndex(mode, i1)
    );
}

float GetFullFieldMeasuredMaxInputNitsByMode(int mode)
{
    return FULLFIELD_100_INPUT_NITS[GetFullFieldWindowCountByMode(mode) - 1];
}

float GetFullFieldMeasuredMaxOutputNitsByMode(int mode)
{
    int count = GetFullFieldWindowCountByMode(mode);
    float maxMeasuredNits = 0.0;

    [loop]
    for (int i = 0; i < count; ++i)
        maxMeasuredNits = max(maxMeasuredNits, GetFullFieldMeasuredNitsByModeAndIndex(mode, i));

    return maxMeasuredNits;
}


// Simulate a grayscale window on black with the live solver.
float4 ComputeFullFieldLiveProjectionByMode(int mode, float inputNits)
{
    float safeInputNits = max(inputNits, 0.0);
    float windowFraction = saturate(GetFullFieldWindowScaleByMode(mode));
    float referenceWhite = max(APLReferenceWhiteNits, 1.0);


    float rawWindowMetric = saturate(safeInputNits / referenceWhite);
    float rawAPL = saturate(windowFraction * rawWindowMetric);
    float displayAPL = rawAPL;
    float remappedSignalNits = safeInputNits;

    if (EnableEOTFBoost && rawAPL > 1e-6)
    {
        float gMax = ComputeCandidateMaxLogGain();

        if (gMax > 1e-6)
        {
            float3 responseNodes = rawAPL.xxx;

            [unroll]
            for (int k = 1; k <= 3; ++k)
            {
                float4 candidateParams = LoadCandidateBoostParams(k);
                float brightPixelMetric = ComputePostBoostMetricForSample(
                    safeInputNits,
                    safeInputNits,
                    candidateParams
                );


                responseNodes[k - 1] = saturate(windowFraction * brightPixelMetric);
            }

            displayAPL = SolveClosedLoopDisplayAPLFromResponseNodes(rawAPL, responseNodes, gMax);
        }

        float sceneLogGain = ComputeSceneLogGainFromAPL(displayAPL);
        float4 liveBoostParams = ComputeBoostRolloffParamsFromSceneLogGain(sceneLogGain);
        remappedSignalNits = ComputePostBoostNitsForSample(
            safeInputNits,
            safeInputNits,
            liveBoostParams
        );
    }

    float predictedMeasuredOutputNits = SampleMeasuredOutputNitsFullFieldByMode(mode, remappedSignalNits);
    return float4(remappedSignalNits, predictedMeasuredOutputNits, displayAPL, 1.0);
}

float GraphTableComp2D(int aplIdx, int nitIdx)
{
    return GRAPH_COMP_TABLE_2D[aplIdx * NIT_COUNT + nitIdx];
}

float GetGraphMeasuredMaxInputNits()
{
    return NIT_POINTS[NIT_COUNT - 1];
}

int FindNitIndex(float inputNits)
{
    [loop]
    for (int i = 0; i < NIT_COUNT - 1; ++i)
    {
        if (inputNits < NIT_POINTS[i + 1])
            return i;
    }

    return NIT_COUNT - 2;
}

float LookupGraphCompForAPLRow2D(int aplIdx, float inputNits)
{
    float clampedNits = clamp(inputNits, NIT_POINTS[0], NIT_POINTS[NIT_COUNT - 1]);
    int n0 = FindNitIndex(clampedNits);
    int n1 = min(n0 + 1, NIT_COUNT - 1);

    return SegmentLerp(
        clampedNits,
        NIT_POINTS[n0], GraphTableComp2D(aplIdx, n0),
        NIT_POINTS[n1], GraphTableComp2D(aplIdx, n1)
    );
}

float LookupMeasuredComp2DGraph(float aplPct, float inputNits)
{
    float clampedAPL = clamp(aplPct, GRAPH_APL_POINTS[0], GRAPH_APL_POINTS[GRAPH_APL_COUNT - 1]);
    int a0 = FindGraphAPLIndex(clampedAPL);
    int a1 = min(a0 + 1, GRAPH_APL_COUNT - 1);

    return SegmentLerp(
        clampedAPL,
        GRAPH_APL_POINTS[a0], LookupGraphCompForAPLRow2D(a0, inputNits),
        GRAPH_APL_POINTS[a1], LookupGraphCompForAPLRow2D(a1, inputNits)
    );
}

float SampleRealMeasuredOutputNitsForAPL(float aplPct, float targetNits)
{
    float comp = max(LookupMeasuredComp2DGraph(aplPct, targetNits), 1e-6);
    return targetNits / comp;
}

float GetAPLMaxMeasuredNits(float aplPct)
{
    float maxMeasured = 0.0;

    [loop]
    for (int i = 0; i < NIT_COUNT; ++i)
    {
        float targetNits = NIT_POINTS[i];
        maxMeasured = max(maxMeasured, SampleRealMeasuredOutputNitsForAPL(aplPct, targetNits));
    }

    return maxMeasured;
}

float SampleCorrectedOutputNitsForAPL(float aplPct, float boostedTargetNits, float maxMeasuredNits)
{
    float comp = max(LookupMeasuredComp2DGraph(aplPct, boostedTargetNits), 1e-6);
    return min(boostedTargetNits / comp, maxMeasuredNits);
}


float ApplyGraphInputSignalLimitNits(float inputNits)
{
    float safeInputNits = max(inputNits, 0.0);

    if (GraphInputSignalLimitNits > 0.0)
        return min(safeInputNits, GraphInputSignalLimitNits);

    return safeInputNits;
}

float ComputeGraphCurveMeasuredRawOutputNits(bool useFullFieldWindowProjection, int fullFieldWindowMode, float graphRawAPLPercent, float inputNits)
{
    float limitedInputNits = ApplyGraphInputSignalLimitNits(inputNits);

    if (useFullFieldWindowProjection)
        return SampleMeasuredOutputNitsFullFieldByMode(fullFieldWindowMode, limitedInputNits);

    return SampleRealMeasuredOutputNitsForAPL(graphRawAPLPercent, limitedInputNits);
}

float ComputeBT2390ReferenceOutputNits(float inputNits, float sourcePeakNits, float targetPeakNits)
{
    return ApplyBT2390EETFToNits(inputNits, sourcePeakNits, targetPeakNits);
}

float GraphAxisCoordinateWithPQMax(float nits, float axisMaxNits, float axisMaxPQ)
{
    float safeNits = max(nits, 0.0);
    float safeAxisMaxNits = max(axisMaxNits, 1.0);

    if (GraphUsePQSpace)
        return NitsToPQ(safeNits) / max(axisMaxPQ, 1e-6);

    return safeNits / safeAxisMaxNits;
}

float GraphTickValueFromFractionWithPQMax(float frac, float axisMaxNits, float axisMaxPQ)
{
    float safeAxisMaxNits = max(axisMaxNits, 1e-6);
    float safeFrac = saturate(frac);

    if (!GraphUsePQSpace)
        return safeAxisMaxNits * safeFrac;

    float tickPQ = axisMaxPQ * safeFrac;
    return max(PQToLinearScalar(tickPQ) * 10000.0, 0.0);
}

float GraphSampleNitsFromFraction(float frac, float axisMaxNits, float axisMaxPQ)
{
    return GraphTickValueFromFractionWithPQMax(frac, axisMaxNits, axisMaxPQ);
}

float2 ToGraphPointWithPQMax(float2 graphPos, float2 graphSize, float axisMaxNits, float axisMaxPQ, float xNits, float yNits)
{
    float nx = saturate(GraphAxisCoordinateWithPQMax(xNits, axisMaxNits, axisMaxPQ));
    float ny = GraphAxisCoordinateWithPQMax(yNits, axisMaxNits, axisMaxPQ);
    return graphPos + float2(nx * graphSize.x, (1.0 - ny) * graphSize.y);
}

float DistanceToSegment(float2 p, float2 a, float2 b, out float h)
{
    float2 pa = p - a;
    float2 ba = b - a;
    float denom = max(dot(ba, ba), 1e-6);
    h = saturate(dot(pa, ba) / denom);
    return length(pa - ba * h);
}

float DrawGraphLine(float2 p, float2 a, float2 b, float thickness)
{
    float pad = thickness * 2.2;
    float2 bbMin = min(a, b) - pad.xx;
    float2 bbMax = max(a, b) + pad.xx;

    if (p.x < bbMin.x || p.x > bbMax.x || p.y < bbMin.y || p.y > bbMax.y)
        return 0.0;

    float h;
    float d = DistanceToSegment(p, a, b, h);
    return 1.0 - smoothstep(thickness, thickness * 1.8, d);
}

float DrawGraphDashedLine(float2 p, float2 a, float2 b, float thickness, float dashCount)
{
    float pad = thickness * 2.2;
    float2 bbMin = min(a, b) - pad.xx;
    float2 bbMax = max(a, b) + pad.xx;

    if (p.x < bbMin.x || p.x > bbMax.x || p.y < bbMin.y || p.y > bbMax.y)
        return 0.0;

    float h;
    float d = DistanceToSegment(p, a, b, h);
    float lineMask = 1.0 - smoothstep(thickness, thickness * 1.8, d);
    float dashMask = step(frac(h * dashCount), 0.55);
    return lineMask * dashMask;
}

float DrawGraphRect(float2 p, float2 minP, float2 maxP, float thickness)
{
    float inside = step(minP.x, p.x) * step(minP.y, p.y) * step(p.x, maxP.x) * step(p.y, maxP.y);
    float left   = 1.0 - smoothstep(thickness, thickness * 1.8, abs(p.x - minP.x));
    float right  = 1.0 - smoothstep(thickness, thickness * 1.8, abs(p.x - maxP.x));
    float top    = 1.0 - smoothstep(thickness, thickness * 1.8, abs(p.y - minP.y));
    float bottom = 1.0 - smoothstep(thickness, thickness * 1.8, abs(p.y - maxP.y));
    return inside * saturate(left + right + top + bottom);
}

int CountDigitsInt(int value)
{
    int v = max(value, 0);

    if (v >= 10000) return 5;
    if (v >= 1000) return 4;
    if (v >= 100) return 3;
    if (v >= 10) return 2;
    return 1;
}

float DrawDigitAt(float2 texcoord, float2 topRight, float scale, float aspect, int digit)
{
    float2 uv = texcoord;
    uv.x *= aspect;

    float2 anchor = topRight;
    anchor.x *= aspect;

    uv -= anchor;
    uv.x = -uv.x;

    return GetDigit(digit, uv / scale);
}

float DrawNumberRightAligned(float2 texcoord, float2 topRight, float scale, float aspect, int value)
{
    uint v = uint(max(value, 0));
    int digits = CountDigitsInt(int(v));
    float stepX = (scale * 0.82) / max(aspect, 1e-6);
    float mask = 0.0;

    mask += DrawDigitAt(texcoord, topRight, scale, aspect, int(v % 10u));

    if (digits >= 2)
        mask += DrawDigitAt(texcoord, topRight - float2(stepX, 0.0), scale, aspect, int((v / 10u) % 10u));

    if (digits >= 3)
        mask += DrawDigitAt(texcoord, topRight - float2(stepX * 2.0, 0.0), scale, aspect, int((v / 100u) % 10u));

    if (digits >= 4)
        mask += DrawDigitAt(texcoord, topRight - float2(stepX * 3.0, 0.0), scale, aspect, int((v / 1000u) % 10u));

    if (digits >= 5)
        mask += DrawDigitAt(texcoord, topRight - float2(stepX * 4.0, 0.0), scale, aspect, int((v / 10000u) % 10u));

    return saturate(mask);
}

float DrawNumberCentered(float2 texcoord, float2 centerTop, float scale, float aspect, int value)
{
    int digits = CountDigitsInt(value);
    float stepX = (scale * 0.82) / max(aspect, 1e-6);
    float totalWidth = stepX * float(max(digits - 1, 0));
    float2 topRight = centerTop + float2(totalWidth * 0.5, 0.0);
    return DrawNumberRightAligned(texcoord, topRight, scale, aspect, value);
}

float3 DrawAPLGraphOverlay(float2 texcoord, float3 sceneColor)
{
    float aspect = ReShade::ScreenSize.x / ReShade::ScreenSize.y;
    float2 p = texcoord;
    p.x *= aspect;


    float2 graphPos = float2(0.055 * aspect, 0.48);
    float2 graphSize = float2(0.43 * aspect, 0.44);
    float2 graphMin = graphPos;
    float2 graphMax = graphPos + graphSize;

    float thickness = 0.00105;
    float curveThickness = thickness * 0.95;
    float refThickness = thickness * 0.90;
    float gridThickness = 0.00050;
    float tickThickness = 0.00075;
    float labelScale = 0.014;
    float digitStepScaled = labelScale * 0.82;
    float margin = thickness * 5.0;

    float graphAxisMaxNits = clamp(GraphAxisMaxNits, 1.0, 10000.0);
    bool useFullFieldWindowProjection = GraphUseFullFieldWindowProjection;
    int fullFieldWindowMode = GraphProjectionWindowSize;
    float4 graphParams = tex2Dlod(SamplerGraphParams, float4(0.5, 0.5, 0.0, 0.0));
    float graphMaxMeasuredNits = useFullFieldWindowProjection
        ? GetFullFieldMeasuredMaxOutputNitsByMode(fullFieldWindowMode)
        : graphParams.g;
    float graphAxisMaxPQ = GraphUsePQSpace ? max(graphParams.b, 1e-6) : 0.0;

    float graphXMin = graphMin.x - margin;
    float graphXMax = graphMax.x + margin;

    float xLabelMinX = graphMin.x - labelScale * 2.0;
    float xLabelMaxX = graphMax.x + labelScale * 2.0;
    float xLabelMinY = graphMax.y - margin;
    float xLabelMaxY = graphMax.y + 0.010 + labelScale * 1.25;

    int maxAxisLabelDigits = CountDigitsInt((int)round(graphAxisMaxNits));
    float yLabelAnchorX = graphPos.x - graphSize.x * 0.035;
    float yLabelMinX = yLabelAnchorX - digitStepScaled * (float(maxAxisLabelDigits) + 0.25) - labelScale * 0.35;
    float yLabelMaxX = graphPos.x + margin;
    float yLabelMinY = graphMin.y - labelScale * 0.6;
    float yLabelMaxY = graphMax.y + labelScale * 0.6;

    if (p.x < min(yLabelMinX, xLabelMinX) || p.x > max(graphXMax, xLabelMaxX))
        return sceneColor;

    bool inGraphX = (p.x >= graphXMin && p.x <= graphXMax);

    bool inGraphCore = inGraphX && (p.y >= graphMin.y - margin) && (p.y <= graphMax.y + margin);
    bool inXLabelRegion = (p.x >= xLabelMinX) && (p.x <= xLabelMaxX) && (p.y >= xLabelMinY) && (p.y <= xLabelMaxY);
    bool inYLabelRegion = (p.x >= yLabelMinX) && (p.x <= yLabelMaxX) && (p.y >= yLabelMinY) && (p.y <= yLabelMaxY);

    if (!inGraphCore && !inXLabelRegion && !inYLabelRegion)
        return sceneColor;

    float inside = step(graphMin.x, p.x) * step(graphMin.y, p.y) * step(p.x, graphMax.x) * step(p.y, graphMax.y);

    float frameMask = 0.0;
    float gridMask = 0.0;
    float tickMask = 0.0;
    float labelMask = 0.0;
    float refMask = 0.0;
    float idealPQRefMask = 0.0;
    float measuredMask = 0.0;
    float remappedMask = 0.0;
    float correctedMask = 0.0;

    if (inGraphCore)
    {
        frameMask = DrawGraphRect(p, graphMin, graphMax, thickness);


        [loop]
        for (int i = 0; i < 9; i++)
        {
            float uV = (float(i)     + 0.5) / float(GRAPH_LINE_COUNT);
            float uH = (float(i + 9) + 0.5) / float(GRAPH_LINE_COUNT);
            float4 segV = tex2Dlod(SamplerGraphLines, float4(uV, 0.5, 0.0, 0.0));
            float4 segH = tex2Dlod(SamplerGraphLines, float4(uH, 0.5, 0.0, 0.0));
            gridMask += DrawGraphLine(p, segV.xy, segV.zw, gridThickness) * 0.32;
            gridMask += DrawGraphLine(p, segH.xy, segH.zw, gridThickness) * 0.32;
        }


        [loop]
        for (int i = 0; i < 6; i++)
        {
            float uX = (float(i + 18) + 0.5) / float(GRAPH_LINE_COUNT);
            float uY = (float(i + 24) + 0.5) / float(GRAPH_LINE_COUNT);
            float4 segX = tex2Dlod(SamplerGraphLines, float4(uX, 0.5, 0.0, 0.0));
            float4 segY = tex2Dlod(SamplerGraphLines, float4(uY, 0.5, 0.0, 0.0));
            tickMask += DrawGraphLine(p, segX.xy, segX.zw, tickThickness);
            tickMask += DrawGraphLine(p, segY.xy, segY.zw, tickThickness);
        }


        {
            float uRef = (30.0 + 0.5) / float(GRAPH_LINE_COUNT);
            float4 segRef = tex2Dlod(SamplerGraphLines, float4(uRef, 0.5, 0.0, 0.0));
            refMask = DrawGraphDashedLine(p, segRef.xy, segRef.zw, refThickness, 22.0);
        }

    }

    if (inXLabelRegion || inYLabelRegion)
    {
        [loop]
        for (int i = 0; i < 6; i++)
        {


            float uX = (float(i + 18) + 0.5) / float(GRAPH_LINE_COUNT);
            float uY = (float(i + 24) + 0.5) / float(GRAPH_LINE_COUNT);
            float4 segX = tex2Dlod(SamplerGraphLines, float4(uX, 0.5, 0.0, 0.0));
            float4 segY = tex2Dlod(SamplerGraphLines, float4(uY, 0.5, 0.0, 0.0));
            float2 xTick = segX.zw;
            float2 yTick = segY.xy;


            float tickValue = GraphTickValueFromFractionWithPQMax(float(i) / 5.0, graphAxisMaxNits, graphAxisMaxPQ);
            int tickLabel = (int)round(tickValue);

            if (inXLabelRegion)
            {
                float2 xLabelCenter = float2(xTick.x / max(aspect, 1e-6), graphMax.y + 0.010);
                labelMask += DrawNumberCentered(texcoord, xLabelCenter, labelScale, aspect, tickLabel);
            }

            if (inYLabelRegion)
            {
                float2 yLabelTopRight = float2(yLabelAnchorX / max(aspect, 1e-6), yTick.y - labelScale * 0.52);
                labelMask += DrawNumberRightAligned(texcoord, yLabelTopRight, labelScale, aspect, tickLabel);
            }
        }
    }

    if (inGraphCore)
    {


        float curveX = saturate((p.x - graphMin.x) / max(graphSize.x, 1e-6));
        int centerSegment = clamp(
            int(floor(curveX * float(GRAPH_CURVE_SAMPLES - 1))),
            0,
            GRAPH_CURVE_SAMPLES - 2
        );

        [unroll]
        for (int neighbor = 0; neighbor < 5; ++neighbor)
        {
            int s = clamp(centerSegment + neighbor - 2, 0, GRAPH_CURVE_SAMPLES - 2);
            float u = (float(s) + 0.5) / float(GRAPH_CURVE_SAMPLES);

            float4 remappedSeg = tex2Dlod(SamplerGraphCurves, float4(u, 0.125, 0.0, 0.0));
            if (remappedSeg.x >= 0.0)
                remappedMask = max(remappedMask, DrawGraphLine(p, remappedSeg.xy, remappedSeg.zw, curveThickness * 0.95));

            float4 correctedSeg = tex2Dlod(SamplerGraphCurves, float4(u, 0.375, 0.0, 0.0));
            if (correctedSeg.x >= 0.0)
                correctedMask = max(correctedMask, DrawGraphLine(p, correctedSeg.xy, correctedSeg.zw, curveThickness));

            float4 measuredSeg = tex2Dlod(SamplerGraphCurves, float4(u, 0.625, 0.0, 0.0));
            if (measuredSeg.x >= 0.0)
                measuredMask = max(measuredMask, DrawGraphLine(p, measuredSeg.xy, measuredSeg.zw, curveThickness));

            if (GraphShowBT2390Reference && graphMaxMeasuredNits > 0.0)
            {
                float4 referenceSeg = tex2Dlod(SamplerGraphCurves, float4(u, 0.875, 0.0, 0.0));
                if (referenceSeg.x >= 0.0)
                    idealPQRefMask = max(
                        idealPQRefMask,
                        DrawGraphDashedLine(p, referenceSeg.xy, referenceSeg.zw, refThickness * 0.95, 18.0)
                    );
            }
        }
    }

    float bgMask = inside * 0.12;
    float3 graphColor = sceneColor;
    graphColor = lerp(graphColor, float3(0.0, 0.0, 0.0), bgMask * saturate(GraphOpacity * 0.95));
    graphColor = lerp(graphColor, float3(0.58, 0.58, 0.58) * OSDBrightness * 1.25, saturate(gridMask) * GraphOpacity);
    graphColor = lerp(graphColor, float3(0.90, 0.90, 0.90) * OSDBrightness * 1.45, saturate(tickMask) * GraphOpacity);
    graphColor = lerp(graphColor, float3(1.0, 1.0, 1.0) * OSDBrightness * 1.8, saturate(frameMask) * GraphOpacity);
    graphColor = lerp(graphColor, float3(0.85, 0.85, 0.85) * OSDBrightness * 1.7, saturate(labelMask) * saturate(GraphOpacity + 0.05));
    float measuredMaskSat = saturate(measuredMask);
    float correctedMaskSat = saturate(correctedMask);

    float3 measuredCurveColor = float3(0.62, 0.82, 1.00);
    float3 correctedCurveColor = float3(0.62, 0.62, 0.62);

    graphColor = lerp(graphColor, float3(0.40, 0.65, 1.00) * OSDBrightness * 2.0, saturate(refMask) * GraphOpacity);
    graphColor = lerp(graphColor, float3(1.00, 0.35, 0.92) * OSDBrightness * 2.0, saturate(idealPQRefMask) * saturate(GraphOpacity + 0.02));
    graphColor = lerp(graphColor, measuredCurveColor * OSDBrightness * 1.95, measuredMaskSat * saturate(GraphOpacity * 0.95));
    graphColor = lerp(graphColor, float3(0.30, 0.88, 0.42) * OSDBrightness * 1.55, saturate(remappedMask) * saturate(GraphOpacity + 0.06));
    graphColor = lerp(graphColor, correctedCurveColor * OSDBrightness * 1.85, correctedMaskSat * saturate(GraphOpacity + 0.20));

    return saturate(graphColor);
}

#endif


// ============================================================================
// 7. LIVE APL MEASUREMENT & SOLVER PASSES (PASSES 0 - 4)
// ============================================================================

// Bilinear lookup in the 129-node PQ decode table.
float APL_FastPQCodeToNits(float pqCode)
{


    float u = (saturate(pqCode) * 128.0 + 0.5) * (1.0 / 129.0);
    return tex2Dlod(SamplerAPLFastPQNits, float4(u, 0.5, 0.0, 0.0)).r;
}

float3 APL_FastPQToNits(float3 pq)
{
    return float3(
        APL_FastPQCodeToNits(pq.r),
        APL_FastPQCodeToNits(pq.g),
        APL_FastPQCodeToNits(pq.b));
}

int APL_QuantizeNitsQ4(float nits)
{
    return clamp((int)floor(max(nits, 0.0) * 4.0 + 0.5), 0, 40000);
}

int APL_QuantizeMaxNits2(float nits)
{


    return clamp((int)floor(max(nits, 0.0) * 0.5 + 0.5), 0, 5000);
}

int APL_ActiveHistogramBins()
{
    return (IsEOTFBoostActive() && IsColorPreserveEnabled()) ? APL_FFH_MAX_BINS : APL_FFH_LUMA_BINS;
}

int APL_HistogramLumaBin64(int lumaQ4)
{
    if (lumaQ4 <= 0) return 0;
    int exponent = firstbithigh(lumaQ4);
    int subBin = (exponent >= 2) ? ((lumaQ4 >> (exponent - 2)) & 3) : 0;
    return min(exponent * 4 + subBin, APL_FFH_LUMA_BINS - 1);
}

int APL_HistogramColorRatioBin(int lumaQ4, int maxQ4)
{
    int safeLumaQ4 = max(lumaQ4, 1);
    int ratioBin = 0;
    ratioBin += (maxQ4 >= safeLumaQ4 * 2) ? 1 : 0;
    ratioBin += (maxQ4 >= safeLumaQ4 * 4) ? 1 : 0;
    ratioBin += (maxQ4 >= safeLumaQ4 * 8) ? 1 : 0;
    return min(ratioBin, APL_FFH_COLOR_RATIO_BINS - 1);
}

void APL_HistogramLumaBinBoundsQ4(int lumaBin, out int lowerQ4, out int upperQ4)
{
    lowerQ4 = 0;
    upperQ4 = 0;

    int exponent = lumaBin >> 2;
    int subBin = lumaBin & 3;

    if (exponent < 2)
    {
        lowerQ4 = (exponent == 0) ? 0 : (1 << exponent);
        upperQ4 = (1 << (exponent + 1)) - 1;
    }
    else
    {
        int stepQ4 = 1 << (exponent - 2);
        lowerQ4 = (1 << exponent) + subBin * stepQ4;
        upperQ4 = lowerQ4 + stepQ4 - 1;
    }

    upperQ4 = min(upperQ4, 40000);
    lowerQ4 = min(lowerQ4, upperQ4);
}

int APL_EncodeWithinBinOffset10(int lumaQ4, int lumaBin)
{
    int lowerQ4 = 0;
    int upperQ4 = 0;
    APL_HistogramLumaBinBoundsQ4(lumaBin, lowerQ4, upperQ4);

    uint rangeQ4 = uint(upperQ4 - lowerQ4);
    if (rangeQ4 == 0u)
        return 0;

    uint positionQ4 = uint(clamp(lumaQ4, lowerQ4, upperQ4) - lowerQ4);
    uint numerator = positionQ4 * uint(APL_FFH_PACK_OFFSET_SCALE);
    uint offset10 = (numerator + (rangeQ4 >> 1)) / rangeQ4;
    return int(min(offset10, uint(APL_FFH_PACK_OFFSET_SCALE)));
}

float APL_ReconstructMeanLumaQ4(int binIndex, bool colorHistogram, float pixelCount, float offsetSum10)
{
    int lumaBin = colorHistogram ? int(uint(binIndex) / uint(APL_FFH_COLOR_RATIO_BINS)) : binIndex;
    int lowerQ4 = 0;
    int upperQ4 = 0;
    APL_HistogramLumaBinBoundsQ4(lumaBin, lowerQ4, upperQ4);
    float rangeQ4 = float(upperQ4 - lowerQ4);

    if (pixelCount <= 0.0 || rangeQ4 <= 0.0)
        return float(lowerQ4);

    float meanOffset10 = offsetSum10 / pixelCount;
    return float(lowerQ4) + rangeQ4 * (meanOffset10 / float(APL_FFH_PACK_OFFSET_SCALE));
}

int2 APL_HistogramBlockCoord(int binIndex)
{
    return int2(binIndex & 15, binIndex >> 4);
}

int2 APL_RowHistogramCoord(int rowIndex, int binIndex)
{
    int2 binCoord = APL_HistogramBlockCoord(binIndex);
    return int2(binCoord.x, rowIndex * APL_FFH_BLOCK_H + binCoord.y);
}

int2 APL_RowExactMaxLumaCoord(int rowIndex)
{
    return int2(APL_FFH_AUX_X, rowIndex * APL_FFH_BLOCK_H);
}

int2 APL_GlobalExactMaxLumaCoord()
{
    return int2(APL_FFH_AUX_X, 0);
}

int APL_DecodeStoredRollingPhase(float storedPhase)
{
#if APL_FULLFRAME_ROLLING_PHASES > 0
    return clamp(int(floor(storedPhase + 0.5)), 0, APL_FULLFRAME_ROLLING_PHASES - 1);
#else
    return 0;
#endif
}

int APL_GetNextRollingPhase(int currentPhase)
{
#if APL_FULLFRAME_ROLLING_PHASES > 0
    int nextPhase = currentPhase + 1;
    return (nextPhase < APL_FULLFRAME_ROLLING_PHASES) ? nextPhase : 0;
#else
    return 0;
#endif
}

int APL_GetPhysicalRowFromDispatchSlot(int dispatchRowSlot, int rollingPhase)
{
#if APL_FULLFRAME_ROLLING_PHASES > 0
    return rollingPhase + dispatchRowSlot * APL_FULLFRAME_ROLLING_PHASES;
#else
    return dispatchRowSlot;
#endif
}

int APL_GetExpectedRowPixelCount(int rowIndex)
{
    int rowStartY = rowIndex * APL_FFH_TILE_SIZE;
    int rowHeight = clamp(BUFFER_HEIGHT - rowStartY, 0, APL_FFH_TILE_SIZE);
    return BUFFER_WIDTH * rowHeight;
}

int APL_GetExpectedTilePixelCount(int tileX, int rowIndex)
{
    int tileStartX = tileX * APL_FFH_TILE_SIZE;
    int tileStartY = rowIndex * APL_FFH_TILE_SIZE;
    int tileWidth = clamp(BUFFER_WIDTH - tileStartX, 0, APL_FFH_TILE_SIZE);
    int tileHeight = clamp(BUFFER_HEIGHT - tileStartY, 0, APL_FFH_TILE_SIZE);
    return tileWidth * tileHeight;
}

// Signature prevents rows built with different runtime settings from mixing.
int APL_GetRollingHistogramSignature(bool colorHistogram)
{


    int signalRef = clamp(int(SIGNAL_REFERENCE_NITS + 0.5), 1, 200);
    return clamp(ResolveEffectiveAPLInputMode(), 0, 1) + (colorHistogram ? 2 : 0) + signalRef * 4 + clamp(APLMetricMode, 0, 2) * 1024;
}

// Experimental APL metric. Luma stays the calibrated default; the other modes work on
// per-channel nits so saturated colors can weigh more than their luma. Neutral pixels are identical in all modes.
float APL_ApplyMetric(float3 channelNits, float lumaNits)
{
    if (APLMetricMode == 0)
        return lumaNits;

    float3 c = max(channelNits, 0.0);
    float meanNits = (c.r + c.g + c.b) * (1.0 / 3.0);
    if (APLMetricMode == 1)
        return meanNits;

    float maxNits = max(c.r, max(c.g, c.b));
    return lerp(meanNits, maxNits, saturate(APLMetricBlendMaxWeight * 0.01));
}

void APL_DecodePackedFullFrameSample(
    int2 pixel,
    bool needsMaxHistogram,
    out int binIndex,
    out int packedContribution,
    out int maxNits2,
    out int lumaQ4,
    out int valid)
{
    binIndex = 0;
    packedContribution = 0;
    maxNits2 = 0;
    lumaQ4 = 0;
    valid = 0;

    if (pixel.x < 0 || pixel.y < 0 || pixel.x >= BUFFER_WIDTH || pixel.y >= BUFFER_HEIGHT)
        return;

    float3 color = tex2Dfetch(ReShade::BackBuffer, pixel).rgb;
    float sceneNits = 0.0;
    float maxChannelNits = 0.0;

    if (ResolveEffectiveAPLInputMode() == APL_MODE_PQ)
    {
        float3 channelNits = APL_FastPQToNits(color);
        sceneNits = APL_ApplyMetric(channelNits, max(GetLuma2020(channelNits), 0.0));
        if (needsMaxHistogram)
            maxChannelNits = max(max(channelNits.r, channelNits.g), channelNits.b);
    }
    else
    {
        sceneNits = max(GetLuma709(color) * SIGNAL_REFERENCE_NITS, 0.0);
        if (APLMetricMode != 0)
            sceneNits = APL_ApplyMetric(HDRSaturationRec709ToRec2020(color) * SIGNAL_REFERENCE_NITS, sceneNits);
        if (needsMaxHistogram)
        {
            float3 rec2020Color = HDRSaturationRec709ToRec2020(color);
            maxChannelNits = max(Max3(rec2020Color), 0.0) * SIGNAL_REFERENCE_NITS;
        }
    }

    lumaQ4 = APL_QuantizeNitsQ4(sceneNits);
    int maxQ4 = needsMaxHistogram ? APL_QuantizeNitsQ4(maxChannelNits) : 0;
    int lumaBin = APL_HistogramLumaBin64(lumaQ4);
    binIndex = needsMaxHistogram
        ? lumaBin * APL_FFH_COLOR_RATIO_BINS + APL_HistogramColorRatioBin(lumaQ4, maxQ4)
        : lumaBin;

    int offset10 = APL_EncodeWithinBinOffset10(lumaQ4, lumaBin);
    packedContribution = APL_FFH_PACK_ONE_COUNT + offset10;
    maxNits2 = needsMaxHistogram ? APL_QuantizeMaxNits2(maxChannelNits) : 0;
    valid = 1;
}

groupshared int APL_SetupRollingPhase;
groupshared int APL_TilePackedCountLuma[APL_FFH_MAX_BINS];
groupshared int APL_TileMaxNits[APL_FFH_MAX_BINS];
groupshared int APL_TileExactMaxLumaQ4;


void APL_AtomicAddMergedTileSample(int binIndex, int packedContribution, int maxNits2, int valid, bool needsMaxHistogram)
{
    if (valid == 0)
        return;

    atomicAdd(APL_TilePackedCountLuma[binIndex], packedContribution);
    if (needsMaxHistogram)
        atomicAdd(APL_TileMaxNits[binIndex], maxNits2);
}


// Integer credit keeps fractional intervals at rates such as 60 Hz on a
// 200 FPS stream. Allow 1 ms of clock quantization and carry that error forward.
bool APL_MeasurementDue(bool hasPrevious)
{
    int rate = max(APLMeasurementRate, 0);
    uint lastMs = uint(tex2Dfetch(StorageAPLMeasurementClock, int2(0, 0)));
    int lastRate = tex2Dfetch(StorageAPLMeasurementClock, int2(2, 0));
    uint deltaMs = MeasurementClockMs - lastMs;
    int credit = 0;
    if (hasPrevious && rate > 0)
    {
        if (rate == lastRate)
        {
            // One second or more always crosses a deadline. Drop missed ticks.
            int total = int(min(deltaMs, 1000u)) * rate
                      + tex2Dfetch(StorageAPLMeasurementClock, int2(1, 0));
            if (deltaMs == 0u || total < 1000 - rate)
                return false;
            credit = (total < 2000) ? total - 1000 : 0;
        }
    }
    tex2Dstore(StorageAPLMeasurementClock, int2(0, 0), int(MeasurementClockMs));
    tex2Dstore(StorageAPLMeasurementClock, int2(1, 0), credit);
    tex2Dstore(StorageAPLMeasurementClock, int2(2, 0), rate);
    return true;
}

void APL_UpdateSmoothClock(bool hasPrevious)
{
    uint nowMs = MeasurementClockMs;
    if (!hasPrevious)
    {
        tex2Dstore(StorageAPLMeasurementClock, int2(3, 0), int(nowMs));
        tex2Dstore(StorageAPLMeasurementClock, int2(4, 0), 0);
        return;
    }

    uint lastSmoothMs = uint(tex2Dfetch(StorageAPLMeasurementClock, int2(3, 0)));
    uint deltaMs = min(nowMs - lastSmoothMs, 1000u);
    tex2Dstore(StorageAPLMeasurementClock, int2(3, 0), int(nowMs));
    tex2Dstore(StorageAPLMeasurementClock, int2(4, 0), int(deltaMs));
}

[shader("compute")]
// Pass 1: build frame constants, copy APL history, and clear updated rows.
void CS_SetupAndClearAPLFullFrameRowHistograms(uint3 threadID : SV_GroupThreadID)
{
    bool aplActive = NeedsAPLProcessing();
    bool boostActive = IsEOTFBoostActive();
    int localIndex = int(threadID.x);
    int activeBins = APL_ActiveHistogramBins();
    bool needsMaxHistogram = boostActive && IsColorPreserveEnabled();
    bool trackExactMax = aplActive && ShowOSD;


    if (localIndex == 0)
    {
        float4 previousAPL = aplActive
            ? tex2Dlod(SamplerAPL, float4(0.5, 0.5, 0.0, 0.0))
            : 0.0.xxxx;
        float storedPhase = aplActive
            ? tex2Dlod(SamplerAPLInstant, float4(0.5, 0.5, 0.0, 0.0)).b
            : 0.0;
        APL_SetupRollingPhase = APL_DecodeStoredRollingPhase(storedPhase);

        APL_UpdateSmoothClock(aplActive && (previousAPL.b > 0.0));

        // A negative phase tells subsequent passes to reuse the completed measurement.
        if (aplActive)
        {
            if (!APL_MeasurementDue(previousAPL.b > 0.0))
                APL_SetupRollingPhase = -1;
        }
        tex2Dstore(StorageAPLPrev, int2(0, 0),
            float4(previousAPL.r, float(APL_SetupRollingPhase), previousAPL.b, previousAPL.a));
    }
    barrier();
    if (APL_SetupRollingPhase < 0)
        return;

    if (localIndex < 3)
    {
        float4 candidateParams = float4(1.0, 0.0, 1.0, 0.0);
        if (boostActive)
        {
            float gMax = ComputeCandidateMaxLogGain();
            float candidateLogGain = gMax * (float(localIndex + 1) / 3.0);
            candidateParams = ComputeBoostRolloffParamsFromSceneLogGain(candidateLogGain);
        }
        tex2Dstore(StorageCandidateBoostParams, int2(localIndex, 0), candidateParams);
    }


    if (aplActive && (ResolveEffectiveAPLInputMode() == APL_MODE_PQ) && localIndex < 129)
    {
        float pqCode = float(localIndex) * (1.0 / 128.0);
        tex2Dstore(StorageAPLFastPQNits, int2(localIndex, 0), PQToLinearScalar(pqCode) * 10000.0);
    }

#if APL_FULLFRAME_ROLLING_PHASES > 0
    int rowSlots = APL_FFH_ROLLING_ROW_SLOTS;
    int totalEntries = rowSlots * activeBins;
    int signature = APL_GetRollingHistogramSignature(needsMaxHistogram);
#else
    int rowSlots = APL_FFH_TILE_COUNT_Y;
    int totalEntries = rowSlots * activeBins;
#endif


    if (aplActive && !trackExactMax)
    {
        [loop]
        for (int rowIndex = localIndex; rowIndex < APL_FFH_TILE_COUNT_Y; rowIndex += 256)
            tex2Dstore(StorageAPLRowHistCount, APL_RowExactMaxLumaCoord(rowIndex), 0);
    }

    if (aplActive)
    {
        [loop]
        for (int entry = localIndex; entry < totalEntries; entry += 256)
        {
            int rowSlot = int(uint(entry) / uint(activeBins));
            int binIndex = entry - rowSlot * activeBins;
            int rowIndex = APL_GetPhysicalRowFromDispatchSlot(rowSlot, APL_SetupRollingPhase);
            if (rowIndex < APL_FFH_TILE_COUNT_Y)
            {
                int2 coord = APL_RowHistogramCoord(rowIndex, binIndex);
                tex2Dstore(StorageAPLRowHistCount, coord, 0);
                tex2Dstore(StorageAPLRowHistOffset10, coord, 0);
                if (needsMaxHistogram)
                    tex2Dstore(StorageAPLRowHistMaxNits, coord, 0);
                if (binIndex == 0)
                {
                    if (trackExactMax)
                        tex2Dstore(StorageAPLRowHistCount, APL_RowExactMaxLumaCoord(rowIndex), 0);
#if APL_FULLFRAME_ROLLING_PHASES > 0
                    tex2Dstore(StorageAPLRowMeta, int2(0, rowIndex), signature << APL_FFH_ROW_META_COUNT_BITS);
#endif
                }
            }
        }
    }
}

[shader("compute")]
// Pass 2: decode source pixels and accumulate row histograms.
void CS_BuildAPLFullFrameRowHistogram(uint3 groupID : SV_GroupID, uint3 threadID : SV_GroupThreadID)
{

    bool aplActive = NeedsAPLProcessing();
    if (!aplActive)
        return;

    uint localIndex = threadID.y * APL_FFH_THREADS_X + threadID.x;
    int activeBins = APL_ActiveHistogramBins();
    bool needsMaxHistogram = IsEOTFBoostActive() && IsColorPreserveEnabled();
    bool trackExactMax = aplActive && ShowOSD;

    int rollingPhase = int(tex2Dfetch(SamplerAPLPrev, int2(0, 0)).g);
    if (rollingPhase < 0)
        return;

    if (localIndex < activeBins)
    {
        APL_TilePackedCountLuma[localIndex] = 0;
        APL_TileMaxNits[localIndex] = 0;
    }
    if (trackExactMax && localIndex == 0)
        APL_TileExactMaxLumaQ4 = 0;
    barrier();

    int physicalRow = APL_GetPhysicalRowFromDispatchSlot(int(groupID.y), rollingPhase);
    bool validPhysicalRow = physicalRow < APL_FFH_TILE_COUNT_Y;
    bool decodeThisGroup = aplActive && validPhysicalRow;

    if (decodeThisGroup)
    {
        int2 pixelBase = int2(int(groupID.x) * APL_FFH_TILE_SIZE, physicalRow * APL_FFH_TILE_SIZE) + int2(threadID.xy) * 2;

        int b0, p0, m0, l0, v0;
        int b1, p1, m1, l1, v1;
        int b2, p2, m2, l2, v2;
        int b3, p3, m3, l3, v3;
        APL_DecodePackedFullFrameSample(pixelBase + int2(0, 0), needsMaxHistogram, b0, p0, m0, l0, v0);
        APL_DecodePackedFullFrameSample(pixelBase + int2(1, 0), needsMaxHistogram, b1, p1, m1, l1, v1);
        APL_DecodePackedFullFrameSample(pixelBase + int2(0, 1), needsMaxHistogram, b2, p2, m2, l2, v2);
        APL_DecodePackedFullFrameSample(pixelBase + int2(1, 1), needsMaxHistogram, b3, p3, m3, l3, v3);

        if (trackExactMax)
            atomicMax(APL_TileExactMaxLumaQ4, max(max(l0, l1), max(l2, l3)));


        if (v1 != 0 && v0 != 0 && b1 == b0) { p0 += p1; m0 += m1; v1 = 0; }
        if (v2 != 0 && v0 != 0 && b2 == b0) { p0 += p2; m0 += m2; v2 = 0; }
        if (v2 != 0 && v1 != 0 && b2 == b1) { p1 += p2; m1 += m2; v2 = 0; }
        if (v3 != 0 && v0 != 0 && b3 == b0) { p0 += p3; m0 += m3; v3 = 0; }
        if (v3 != 0 && v1 != 0 && b3 == b1) { p1 += p3; m1 += m3; v3 = 0; }
        if (v3 != 0 && v2 != 0 && b3 == b2) { p2 += p3; m2 += m3; v3 = 0; }

        APL_AtomicAddMergedTileSample(b0, p0, m0, v0, needsMaxHistogram);
        APL_AtomicAddMergedTileSample(b1, p1, m1, v1, needsMaxHistogram);
        APL_AtomicAddMergedTileSample(b2, p2, m2, v2, needsMaxHistogram);
        APL_AtomicAddMergedTileSample(b3, p3, m3, v3, needsMaxHistogram);
    }
    barrier();

    if (trackExactMax && decodeThisGroup && localIndex == 0)
        atomicMax(StorageAPLRowHistCount, APL_RowExactMaxLumaCoord(physicalRow), APL_TileExactMaxLumaQ4);

    if (decodeThisGroup && localIndex < activeBins)
    {
        int packedValue = APL_TilePackedCountLuma[localIndex];
        int count = packedValue >> APL_FFH_PACK_COUNT_SHIFT;
        if (count > 0)
        {
            int offsetSum10 = packedValue & APL_FFH_PACK_OFFSET_MASK;
            int2 rowCoord = APL_RowHistogramCoord(physicalRow, int(localIndex));
            atomicAdd(StorageAPLRowHistCount, rowCoord, count);
            atomicAdd(StorageAPLRowHistOffset10, rowCoord, offsetSum10);
            if (needsMaxHistogram)
                atomicAdd(StorageAPLRowHistMaxNits, rowCoord, APL_TileMaxNits[localIndex]);
        }
    }

#if APL_FULLFRAME_ROLLING_PHASES > 0


    if (decodeThisGroup && localIndex == 0)
    {
        int tilePixelCount = APL_GetExpectedTilePixelCount(int(groupID.x), physicalRow);
        if (tilePixelCount > 0)
            atomicAdd(StorageAPLRowMeta, int2(0, physicalRow), tilePixelCount);
    }
#endif
}

groupshared uint APL_RowInclude[APL_FFH_TILE_COUNT_Y];
groupshared int APL_StripeCount[APL_FFH_MAX_BINS];
groupshared float APL_StripeOffset10[APL_FFH_MAX_BINS];
groupshared float4 APL_EvalWeightedMetrics[APL_FFH_MAX_BINS];
groupshared float APL_EvalPixelCount[APL_FFH_MAX_BINS];
groupshared float APL_FrameLutGain;

#define APL_REDUCE_EVAL_STAGE(S) \
    if (localIndex < S) { \
        APL_EvalWeightedMetrics[localIndex] += APL_EvalWeightedMetrics[localIndex + S]; \
        APL_EvalPixelCount[localIndex] += APL_EvalPixelCount[localIndex + S]; \
    } \
    barrier();

float UpdateSmoothedLogGain(float targetAPL, float previousLogGain, bool hasHistory)
{
    float targetLogGain = ComputeSceneLogGainFromAPL(targetAPL);
    float smoothedLogGain = targetLogGain;
    if (hasHistory && TransitionSpeed > 0.0)
    {
        // Smooth directly in perceptual log-gain (stops) space using wall-clock
        // timer deltas so brightness transitions stay uniform across the APL
        // curve and unaffected by Frame Gen frametime reporting.
        float tau = (targetLogGain < previousLogGain)
            ? TransitionSpeed * max(TransitionFallScale, 0.0)
            : TransitionSpeed;
        float dtMs = min(max(float(tex2Dfetch(SamplerAPLMeasurementClock, int2(4, 0))), 0.0), 100.0);
        float alpha = ComputeTemporalBlendFactor(tau, dtMs);
        smoothedLogGain = lerp(previousLogGain, targetLogGain, alpha);

        // Snap within 1e-5 stops (~0.0007% luminance) so dark scenes cleanly
        // reach exact 0.0 and take the main-pass fast bypass.
        if (abs(targetLogGain - smoothedLogGain) < 1e-5)
            smoothedLogGain = targetLogGain;
    }

    float4 finalParams = ComputeBoostRolloffParamsFromSceneLogGain(smoothedLogGain);
    tex2Dstore(StorageAPL, int2(0, 0), float4(targetAPL, targetAPL, 1.0, smoothedLogGain));
    tex2Dstore(StorageBoostParams, int2(0, 0), finalParams);
    return finalParams.r;
}

#if HDR_PIPELINE_COMPILED
// 0-pow ST.2084 Linear [0, 1] -> PQ [0, 1] rational fit on u = L^0.25 (used only in scRGB mode).
float NeuralFastLinearToPQ(float linearVal)
{
    float u = sqrt(sqrt(saturate(linearVal)));
    float num = u * (-0.937040 + u * (60.908867 + u * 3.589653));
    float den = 1.0 + u * (20.243761 + u * 42.309906);
    return saturate(num / den);
}

groupshared int   gs_NSMotionAction;
groupshared int   gs_NSMotionMode;
groupshared float gs_NSMotionDtMs;
groupshared float gs_NSMotionStepMs;
groupshared float gs_NSMotionPrevMean;
groupshared float gs_NSMotionCurrMean;
groupshared float gs_NSMotionCurr[256];
groupshared float gs_NSMotionDiff[256];
groupshared float gs_NSMotionMove[256];
groupshared float gs_NSMotionColSum[16];
groupshared float gs_NSMotionColDiff[16];
groupshared float gs_NSMotionColMove[16];

// Single 256-thread group measuring camera-pan motion for HDR Neural Sharpening,
// executed in parallel on groupID.x == 1 alongside the APL solver group.
void RunNeuralSharpenMotionGroup(uint lane)
{
    uint2 gtid = uint2(lane & 15u, lane >> 4u);

    if (lane == 0u)
    {
        int action = 0;
        float dtMs = 16.666667;
        float stepMs = 8.333333;
        float prevMean = 0.0;
        int inputMode = ResolveEffectiveAPLInputMode();
        bool active = EnableNeuralSharpen && (NeuralSharpenMotionBoost > 0.0001) && (inputMode < APL_MODE_SDR);
        gs_NSMotionMode = inputMode;

        if (!active)
        {
            if (tex2Dfetch(StorageNeuralMotionClock, int2(0, 0)) != 0)
            {
                tex2Dstore(StorageNeuralMotionClock, int2(0, 0), 0);
                tex2Dstore(StorageNeuralMotionClock, int2(2, 0), 0);
                tex2Dstore(StorageNeuralMotionState, int2(0, 0), 0.0);
                tex2Dstore(StorageNeuralMotionState, int2(2, 0), 0.0);
            }
        }
        else
        {
            int initialized = tex2Dfetch(StorageNeuralMotionClock, int2(0, 0));
            uint nowMs = MeasurementClockMs;
            if (initialized == 0)
            {
                tex2Dstore(StorageNeuralMotionClock, int2(0, 0), 1);
                tex2Dstore(StorageNeuralMotionClock, int2(1, 0), int(nowMs));
                tex2Dstore(StorageNeuralMotionClock, int2(2, 0), 0);
                tex2Dstore(StorageNeuralMotionState, int2(0, 0), 0.0);
                tex2Dstore(StorageNeuralMotionState, int2(2, 0), 0.0);
                tex2Dstore(StorageNeuralMotionState, int2(3, 0), 8.333333);
                action = 2;
            }
            else
            {
                uint lastMs = uint(tex2Dfetch(StorageNeuralMotionClock, int2(1, 0)));
                int execs = tex2Dfetch(StorageNeuralMotionClock, int2(2, 0)) + 1;
                uint deltaMs = nowMs - lastMs;

                if (deltaMs >= 12u)
                {
                    tex2Dstore(StorageNeuralMotionClock, int2(1, 0), int(nowMs));
                    tex2Dstore(StorageNeuralMotionClock, int2(2, 0), 0);
                    dtMs = float(min(deltaMs, 250u));

                    float measuredStep = clamp(dtMs / float(max(execs, 1)), 1.0, 50.0);
                    float prevEst = tex2Dfetch(StorageNeuralMotionState, int2(3, 0));
                    stepMs = (prevEst > 0.5) ? lerp(prevEst, measuredStep, 0.25) : measuredStep;
                    tex2Dstore(StorageNeuralMotionState, int2(3, 0), stepMs);

                    prevMean = tex2Dfetch(StorageNeuralMotionState, int2(1, 0));
                    action = 3;
                }
                else
                {
                    tex2Dstore(StorageNeuralMotionClock, int2(2, 0), min(execs, 64));
                    float prevSmooth = tex2Dfetch(StorageNeuralMotionState, int2(0, 0));
                    float target     = tex2Dfetch(StorageNeuralMotionState, int2(2, 0));
                    float estStep    = clamp(tex2Dfetch(StorageNeuralMotionState, int2(3, 0)), 1.0, 50.0);
                    float tauMs      = (target > prevSmooth) ? 30.0 : NEURAL_SHARPEN_MOTION_DECAY_MS;
                    float alpha      = 1.0 - exp(-estStep / tauMs);
                    tex2Dstore(StorageNeuralMotionState, int2(0, 0), lerp(prevSmooth, target, alpha));
                }
            }
        }

        gs_NSMotionAction = action;
        gs_NSMotionDtMs = dtMs;
        gs_NSMotionStepMs = stepMs;
        gs_NSMotionPrevMean = prevMean;
    }
    barrier();

    float curr = 0.0;
    float prev = 0.0;
    if (gs_NSMotionAction != 0)
    {
        float2 gridUV = float2(0.10, 0.10) + (float2(gtid) + 0.5) * (0.80 / 16.0);
        float3 sampleRGB = tex2Dlod(ReShade::BackBuffer, float4(gridUV, 0.0, 0.0)).rgb;
        if (gs_NSMotionMode == APL_MODE_PQ)
            curr = GetLuma2020(saturate(sampleRGB));
        else
            curr = NeuralFastLinearToPQ(max(GetLuma709(sampleRGB), 0.0) * (max(SIGNAL_REFERENCE_NITS, 1.0) * 0.0001));
        prev = tex2Dfetch(StorageNeuralMotionPrev, int2(gtid));
        tex2Dstore(StorageNeuralMotionPrev, int2(gtid), curr);
    }
    gs_NSMotionCurr[lane] = curr;
    barrier();

    if (lane < 16u)
    {
        float s = 0.0;
        if (gs_NSMotionAction != 0)
        {
            uint baseIdx = lane * 16u;
            [unroll]
            for (uint k = 0u; k < 16u; ++k)
                s += gs_NSMotionCurr[baseIdx + k];
        }
        gs_NSMotionColSum[lane] = s;
    }
    barrier();

    if (lane == 0u)
    {
        float meanCurr = 0.0;
        if (gs_NSMotionAction != 0)
        {
            float total = 0.0;
            [unroll]
            for (uint k = 0u; k < 16u; ++k)
                total += gs_NSMotionColSum[k];
            meanCurr = total * (1.0 / 256.0);
            if (gs_NSMotionAction == 2)
                tex2Dstore(StorageNeuralMotionState, int2(1, 0), meanCurr);
        }
        gs_NSMotionCurrMean = meanCurr;
    }
    barrier();

    float diffVal = 0.0;
    float moveVal = 0.0;
    if (gs_NSMotionAction == 3)
    {
        float rateScale = 16.666667 / clamp(gs_NSMotionDtMs, 12.0, 100.0);
        float rawDiff = abs(curr - prev);
        float zmDiff  = abs((curr - gs_NSMotionCurrMean) - (prev - gs_NSMotionPrevMean));
        float d = min(rawDiff, zmDiff) * rateScale;
        diffVal = min(d, 0.25);
        moveVal = (d > 0.008) ? 1.0 : 0.0;
    }
    gs_NSMotionDiff[lane] = diffVal;
    gs_NSMotionMove[lane] = moveVal;
    barrier();

    if (lane < 16u)
    {
        float sd = 0.0;
        float sm = 0.0;
        if (gs_NSMotionAction == 3)
        {
            uint baseIdx = lane * 16u;
            [unroll]
            for (uint k = 0u; k < 16u; ++k)
            {
                sd += gs_NSMotionDiff[baseIdx + k];
                sm += gs_NSMotionMove[baseIdx + k];
            }
        }
        gs_NSMotionColDiff[lane] = sd;
        gs_NSMotionColMove[lane] = sm;
    }
    barrier();

    if ((lane == 0u) && (gs_NSMotionAction == 3))
    {
        float sumDiff = 0.0;
        float sumMove = 0.0;
        [unroll]
        for (uint k = 0u; k < 16u; ++k)
        {
            sumDiff += gs_NSMotionColDiff[k];
            sumMove += gs_NSMotionColMove[k];
        }

        float meanDiff = sumDiff * (1.0 / 256.0);
        float coverage = sumMove * (1.0 / 256.0);

        float coverageGate = saturate((coverage - 0.25) * (1.0 / 0.35));
        float magSignal    = saturate((meanDiff * NEURAL_SHARPEN_MOTION_SENSITIVITY - 0.006) * (1.0 / 0.030));
        float panTarget    = (gs_NSMotionDtMs > 200.0) ? 0.0 : (coverageGate * magSignal);

        float prevSmooth = tex2Dfetch(StorageNeuralMotionState, int2(0, 0));
        float tauMs      = (panTarget > prevSmooth) ? 30.0 : NEURAL_SHARPEN_MOTION_DECAY_MS;
        float alpha      = 1.0 - exp(-gs_NSMotionStepMs / tauMs);
        float newSmooth  = lerp(prevSmooth, panTarget, alpha);

        tex2Dstore(StorageNeuralMotionState, int2(0, 0), newSmooth);
        tex2Dstore(StorageNeuralMotionState, int2(1, 0), gs_NSMotionCurrMean);
        tex2Dstore(StorageNeuralMotionState, int2(2, 0), panTarget);
    }
}
#endif

[shader("compute")]
// Pass 3: group 0 reduces persistent row histograms, solves APL, and builds the PQ frame LUT;
// group 1 runs neural sharpen camera-pan motion estimation in parallel on a second SM.
void CS_EvaluateSolveAndSmoothAPLFullFrameHistogram(uint3 groupID : SV_GroupID, uint3 threadID : SV_GroupThreadID)
{
#if HDR_PIPELINE_COMPILED
    if (groupID.x != 0u)
    {
        RunNeuralSharpenMotionGroup(threadID.x);
        return;
    }
#endif
    bool aplActive = NeedsAPLProcessing();
    int localIndex = int(threadID.x);
    if (!aplActive)
    {
        if (localIndex == 0)
        {
            tex2Dstore(StorageAPLInstant, int2(0, 0), 0.0.xxxx);
            tex2Dstore(StorageAPL, int2(0, 0), 0.0.xxxx);
            tex2Dstore(StorageBoostParams, int2(0, 0), float4(1.0, 0.0, 1.0, 0.0));
        }
        if (IsShaderActiveForInputMode() && (ResolveEffectiveAPLInputMode() == APL_MODE_PQ) && (HDRSaturationPercent != 100))
        {
            [unroll]
            for (int k = 0; k < 4; ++k)
            {
                int idx = localIndex + k * 256;
                float pqCode = float(idx) * (1.0 / 1023.0);
                float nits = PQToLinearScalar(pqCode) * 10000.0;
                tex2Dstore(StoragePQFrameNits, int2(idx, 0), nits);
            }
        }
        return;
    }

    bool boostActive = IsEOTFBoostActive();
    bool colorHistogram = boostActive && IsColorPreserveEnabled();
    int activeBins = colorHistogram ? APL_FFH_MAX_BINS : APL_FFH_LUMA_BINS;

    float4 prevData = tex2Dfetch(SamplerAPLPrev, int2(0, 0));
    bool runHistogram = (prevData.g >= 0.0);

    if (runHistogram)
    {
#if APL_FULLFRAME_ROLLING_PHASES > 0
        int expectedSignature = APL_GetRollingHistogramSignature(colorHistogram);
        [loop]
        for (int rowIndex = localIndex; rowIndex < APL_FFH_TILE_COUNT_Y; rowIndex += 256)
        {
            int rowMeta = tex2Dfetch(SamplerAPLRowMeta, int2(0, rowIndex));
            int rowCount = rowMeta & APL_FFH_ROW_META_COUNT_MASK;
            int rowSignature = (rowMeta >> APL_FFH_ROW_META_COUNT_BITS) & 0xFFF;
            APL_RowInclude[rowIndex] = ((rowCount == APL_GetExpectedRowPixelCount(rowIndex)) && (rowSignature == expectedSignature)) ? 1u : 0u;
        }
#else
        [loop]
        for (int rowIndex = localIndex; rowIndex < APL_FFH_TILE_COUNT_Y; rowIndex += 256)
            APL_RowInclude[rowIndex] = 1u;
#endif
    }
    barrier();

    int pixelCountI = 0;
    float offsetSum10 = 0.0;
    float maxSumNits = 0.0;

    if (runHistogram)
    {
        if (!colorHistogram)
        {
            // 64 active bins: stripe rows across 4 threads per bin and batch 4 rows per iteration
            // with unconditional paired Count+Offset10 loads to overlap L2 latency without c > 0 stalls.
            int bin = localIndex & (APL_FFH_LUMA_BINS - 1);
            int stripe = localIndex >> 6;
            int binX = bin & 15;
            int binY = bin >> 4;
            [loop]
            for (int rowBase = stripe; rowBase < APL_FFH_TILE_COUNT_Y; rowBase += 16)
            {
                int r0 = rowBase;
                int r1 = rowBase + 4;
                int r2 = rowBase + 8;
                int r3 = rowBase + 12;
                // ReShade FX logical AND does not short-circuit. Clamp every
                // shared-memory index, while rejecting out-of-range rows as before.
                bool v0 = (r0 < APL_FFH_TILE_COUNT_Y) && (APL_RowInclude[min(r0, APL_FFH_TILE_COUNT_Y - 1)] != 0u);
                bool v1 = (r1 < APL_FFH_TILE_COUNT_Y) && (APL_RowInclude[min(r1, APL_FFH_TILE_COUNT_Y - 1)] != 0u);
                bool v2 = (r2 < APL_FFH_TILE_COUNT_Y) && (APL_RowInclude[min(r2, APL_FFH_TILE_COUNT_Y - 1)] != 0u);
                bool v3 = (r3 < APL_FFH_TILE_COUNT_Y) && (APL_RowInclude[min(r3, APL_FFH_TILE_COUNT_Y - 1)] != 0u);

                if (v0 && v1 && v2 && v3)
                {
                    int2 c0 = int2(binX, r0 * APL_FFH_BLOCK_H + binY);
                    int2 c1 = int2(binX, r1 * APL_FFH_BLOCK_H + binY);
                    int2 c2 = int2(binX, r2 * APL_FFH_BLOCK_H + binY);
                    int2 c3 = int2(binX, r3 * APL_FFH_BLOCK_H + binY);
                    int n0 = tex2Dfetch(SamplerAPLRowHistCount, c0);
                    int o0 = tex2Dfetch(SamplerAPLRowHistOffset10, c0);
                    int n1 = tex2Dfetch(SamplerAPLRowHistCount, c1);
                    int o1 = tex2Dfetch(SamplerAPLRowHistOffset10, c1);
                    int n2 = tex2Dfetch(SamplerAPLRowHistCount, c2);
                    int o2 = tex2Dfetch(SamplerAPLRowHistOffset10, c2);
                    int n3 = tex2Dfetch(SamplerAPLRowHistCount, c3);
                    int o3 = tex2Dfetch(SamplerAPLRowHistOffset10, c3);
                    pixelCountI += (n0 + n1) + (n2 + n3);
                    offsetSum10 += (float(o0) + float(o1)) + (float(o2) + float(o3));
                }
                else
                {
                    if (v0)
                    {
                        int2 c0 = int2(binX, r0 * APL_FFH_BLOCK_H + binY);
                        pixelCountI += tex2Dfetch(SamplerAPLRowHistCount, c0);
                        offsetSum10 += float(tex2Dfetch(SamplerAPLRowHistOffset10, c0));
                    }
                    if (v1)
                    {
                        int2 c1 = int2(binX, r1 * APL_FFH_BLOCK_H + binY);
                        pixelCountI += tex2Dfetch(SamplerAPLRowHistCount, c1);
                        offsetSum10 += float(tex2Dfetch(SamplerAPLRowHistOffset10, c1));
                    }
                    if (v2)
                    {
                        int2 c2 = int2(binX, r2 * APL_FFH_BLOCK_H + binY);
                        pixelCountI += tex2Dfetch(SamplerAPLRowHistCount, c2);
                        offsetSum10 += float(tex2Dfetch(SamplerAPLRowHistOffset10, c2));
                    }
                    if (v3)
                    {
                        int2 c3 = int2(binX, r3 * APL_FFH_BLOCK_H + binY);
                        pixelCountI += tex2Dfetch(SamplerAPLRowHistCount, c3);
                        offsetSum10 += float(tex2Dfetch(SamplerAPLRowHistOffset10, c3));
                    }
                }
            }
            APL_StripeCount[localIndex] = pixelCountI;
            APL_StripeOffset10[localIndex] = offsetSum10;
        }
        else
        {
            // 256 active bins: each thread reduces one bin across all valid rows.
            int binX = localIndex & 15;
            int binY = localIndex >> 4;
            [loop]
            for (int rowIndex = 0; rowIndex < APL_FFH_TILE_COUNT_Y; ++rowIndex)
            {
                if (APL_RowInclude[rowIndex] != 0u)
                {
                    int2 sourceCoord = int2(binX, rowIndex * APL_FFH_BLOCK_H + binY);
                    pixelCountI += tex2Dfetch(SamplerAPLRowHistCount, sourceCoord);
                    offsetSum10 += float(tex2Dfetch(SamplerAPLRowHistOffset10, sourceCoord));
                    maxSumNits += float(tex2Dfetch(SamplerAPLRowHistMaxNits, sourceCoord));
                }
            }
        }
    }
    barrier();

    float4 weighted = 0.0.xxxx;
    float pixelCount = 0.0;

    if (runHistogram && localIndex < activeBins)
    {
        if (!colorHistogram)
        {
            pixelCountI = APL_StripeCount[localIndex]
                        + APL_StripeCount[localIndex + 64]
                        + APL_StripeCount[localIndex + 128]
                        + APL_StripeCount[localIndex + 192];
            offsetSum10 = APL_StripeOffset10[localIndex]
                        + APL_StripeOffset10[localIndex + 64]
                        + APL_StripeOffset10[localIndex + 128]
                        + APL_StripeOffset10[localIndex + 192];
        }
        if (pixelCountI > 0)
        {
            pixelCount = float(pixelCountI);
            float meanLumaQ4 = APL_ReconstructMeanLumaQ4(localIndex, colorHistogram, pixelCount, offsetSum10);
            float sceneNits = max(meanLumaQ4 * 0.25, 0.0);
            float rawMetric = saturate(sceneNits / max(APLReferenceWhiteNits, 1.0));
            float3 candidateMetrics = rawMetric.xxx;

            if (boostActive)
            {
                float maxChannelNits = 0.0;
                if (colorHistogram)
                    maxChannelNits = max((maxSumNits / pixelCount) * 2.0, sceneNits);
                candidateMetrics.x = ComputePostBoostMetricForSample(sceneNits, maxChannelNits, LoadCandidateBoostParams(1));
                candidateMetrics.y = ComputePostBoostMetricForSample(sceneNits, maxChannelNits, LoadCandidateBoostParams(2));
                candidateMetrics.z = ComputePostBoostMetricForSample(sceneNits, maxChannelNits, LoadCandidateBoostParams(3));
            }

            weighted = float4(rawMetric, candidateMetrics) * pixelCount;
        }
    }

    APL_EvalWeightedMetrics[localIndex] = weighted;
    APL_EvalPixelCount[localIndex] = pixelCount;
    barrier();

    APL_REDUCE_EVAL_STAGE(128)
    APL_REDUCE_EVAL_STAGE(64)
    APL_REDUCE_EVAL_STAGE(32)
    APL_REDUCE_EVAL_STAGE(16)
    APL_REDUCE_EVAL_STAGE(8)
    APL_REDUCE_EVAL_STAGE(4)
    APL_REDUCE_EVAL_STAGE(2)
    APL_REDUCE_EVAL_STAGE(1)

    if (localIndex == 0)
    {
        float frameGain = 1.0;

        if (!runHistogram)
        {
            if (boostActive)
            {
                frameGain = UpdateSmoothedLogGain(prevData.r, prevData.a, prevData.b > 0.0);
            }
            else
            {
                tex2Dstore(StorageAPL, int2(0, 0), float4(prevData.r, prevData.r, 1.0, 0.0));
                tex2Dstore(StorageBoostParams, int2(0, 0), float4(1.0, 0.0, 1.0, 0.0));
            }
        }
        else
        {
            float rawAPL = 0.0;
            float3 responseNodes = 0.0.xxx;
            float exactRollingMaxNits = 0.0;
            float totalPixelCount = APL_EvalPixelCount[0];

            if (totalPixelCount > 0.0)
            {
                float4 averages = APL_EvalWeightedMetrics[0] / totalPixelCount;
                rawAPL = saturate(averages.r);
                responseNodes = saturate(averages.gba);
                if (ShowOSD)
                {
                    int exactMaxLumaQ4 = 0;
                    [loop]
                    for (int rowIndex = 0; rowIndex < APL_FFH_TILE_COUNT_Y; ++rowIndex)
                    {
                        if (APL_RowInclude[rowIndex] != 0u)
                            exactMaxLumaQ4 = max(exactMaxLumaQ4, tex2Dfetch(SamplerAPLRowHistCount, APL_RowExactMaxLumaCoord(rowIndex)));
                    }
                    exactRollingMaxNits = float(exactMaxLumaQ4) * 0.25;
                }
            }

            int currentRollingPhase = APL_DecodeStoredRollingPhase(prevData.g);
            int nextRollingPhase = APL_GetNextRollingPhase(currentRollingPhase);

            tex2Dstore(
                StorageAPLInstant,
                int2(0, 0),
                float4(rawAPL, exactRollingMaxNits, float(nextRollingPhase), (totalPixelCount > 0.0) ? 1.0 : 0.0)
            );

            if (boostActive)
            {
                float gMax = ComputeCandidateMaxLogGain();
                float currentDisplayAPL = SolveClosedLoopDisplayAPLFromResponseNodes(rawAPL, responseNodes, gMax);
                frameGain = UpdateSmoothedLogGain(currentDisplayAPL, prevData.a, prevData.b > 0.0);
            }
            else
            {
                tex2Dstore(StorageAPL, int2(0, 0), float4(rawAPL, rawAPL, 1.0, 0.0));
                tex2Dstore(StorageBoostParams, int2(0, 0), float4(1.0, 0.0, 1.0, 0.0));
            }
        }

        APL_FrameLutGain = frameGain;
    }
    barrier();

    if (ResolveEffectiveAPLInputMode() == APL_MODE_PQ)
    {
        float frameGain = max(APL_FrameLutGain, 0.0);
        bool buildFusedBoost = (frameGain > 1.000001) && (HDRSaturationPercent == 100) && !IsColorPreserveEnabled();
        [unroll]
        for (int k = 0; k < 4; ++k)
        {
            int idx = localIndex + k * 256;
            float pqCode = float(idx) * (1.0 / 1023.0);
            float nits = PQToLinearScalar(pqCode) * 10000.0;
            float boostedPQ = buildFusedBoost
                ? LinearToPQBT2100(saturate((nits * frameGain) / 10000.0))
                : pqCode;
            tex2Dstore(StoragePQFrameNits, int2(idx, 0), nits);
            tex2Dstore(StoragePQFrameBoost, int2(idx, 0), boostedPQ);
        }
    }
}

#undef APL_REDUCE_EVAL_STAGE


// ============================================================================
// 8. OSD RENDERING (4x16 MONOSPACE GRID)
// ============================================================================

#define OSD_G_DOT 10
#define OSD_G_PCT 11
#define OSD_G_SP  12
#define OSD_G_A   13
#define OSD_G_B   14
#define OSD_G_C   15
#define OSD_G_D   16
#define OSD_G_E   17
#define OSD_G_G   18
#define OSD_G_I   19
#define OSD_G_K   20
#define OSD_G_L   21
#define OSD_G_M   22
#define OSD_G_N   23
#define OSD_G_O   24
#define OSD_G_P   25
#define OSD_G_Q   26
#define OSD_G_R   27
#define OSD_G_S   28
#define OSD_G_T   29
#define OSD_G_U   30
#define OSD_G_W   31

// 3x5 bitpacked glyphs (bit = x + y * 3, x=0..2 left-to-right, y=0..4 bottom-to-top).
// Indices 0..9 match digits '0'..'9'; 10..31 match symbols and letters above.
static const uint OSD_GLYPHS[32] =
{
    31599u,  9362u, 31183u, 31143u, 23524u, 29671u, 29679u, 31012u, 31727u, 31719u,
        2u,  6284u,     0u,
    11245u, 15083u, 25166u, 15211u, 29391u, 25454u, 29847u, 23277u,  4687u, 24557u,
    24573u, 31599u, 15049u, 31612u, 15085u, 29671u, 29842u, 23407u, 23421u
};

// Fixed 8-column row labels (rows 0..3).
static const int OSD_LABELS[40] =
{
    OSD_G_R, OSD_G_A, OSD_G_W, OSD_G_SP, OSD_G_A, OSD_G_P, OSD_G_L, OSD_G_SP,
    OSD_G_O, OSD_G_U, OSD_G_T, OSD_G_SP, OSD_G_A, OSD_G_P, OSD_G_L, OSD_G_SP,
    OSD_G_R, OSD_G_A, OSD_G_W, OSD_G_SP, OSD_G_N, OSD_G_I, OSD_G_T, OSD_G_S,
    OSD_G_A, OSD_G_P, OSD_G_L, OSD_G_SP, OSD_G_M, OSD_G_O, OSD_G_D, OSD_G_E,
    OSD_G_M, OSD_G_E, OSD_G_T, OSD_G_R, OSD_G_I, OSD_G_C, OSD_G_SP, OSD_G_SP
};

// Right-aligned 5-column APL metric strings (0=LUMA, 1=MEAN, 2=BLEND). Shown on row 4 only for experimental metrics.
static const int OSD_METRICS[15] =
{
    OSD_G_SP, OSD_G_L, OSD_G_U, OSD_G_M, OSD_G_A,
    OSD_G_SP, OSD_G_M, OSD_G_E, OSD_G_A, OSD_G_N,
    OSD_G_B,  OSD_G_L, OSD_G_E, OSD_G_N, OSD_G_D
};

// Right-aligned 5-column mode strings indexed by APL_MODE_* (0=SCRGB, 1=PQ, 2=SDR, 3=UNK).
static const int OSD_MODES[20] =
{
    OSD_G_S,  OSD_G_C,  OSD_G_R,  OSD_G_G, OSD_G_B,
    OSD_G_SP, OSD_G_SP, OSD_G_SP, OSD_G_P, OSD_G_Q,
    OSD_G_SP, OSD_G_SP, OSD_G_S,  OSD_G_D, OSD_G_R,
    OSD_G_SP, OSD_G_SP, OSD_G_U,  OSD_G_N, OSD_G_K
};

static const uint OSD_POW10[5] = { 10000u, 1000u, 100u, 10u, 1u };

int OSD_FormatPercentCell(uint pctX100, int col)
{
    int ch = OSD_G_SP;
    uint integerPart = pctX100 / 100u;
    uint fracPart = pctX100 % 100u;

    if (col == 9)       ch = (integerPart >= 100u) ? int((integerPart / 100u) % 10u) : OSD_G_SP;
    else if (col == 10) ch = (integerPart >= 10u)  ? int((integerPart / 10u) % 10u)  : OSD_G_SP;
    else if (col == 11) ch = int(integerPart % 10u);
    else if (col == 12) ch = OSD_G_DOT;
    else if (col == 13) ch = int((fracPart / 10u) % 10u);
    else if (col == 14) ch = int(fracPart % 10u);
    else if (col == 15) ch = OSD_G_PCT;

    return ch;
}

int OSD_FormatUint5Cell(uint value, int col)
{
    int ch = OSD_G_SP;
    if (col >= 11 && col <= 15)
    {
        int idx = col - 11;
        uint divisor = OSD_POW10[idx];
        if (idx == 4 || value >= divisor)
            ch = int((value / divisor) % 10u);
    }
    return ch;
}

int OSD_GetCellChar(int row, int col, float rawInputAPL, float outputAPL, float maxSceneNits, int inputMode)
{
    int ch = OSD_G_SP;

    if (col < 8)
    {
        ch = OSD_LABELS[row * 8 + col];
    }
    else if (row == 0 && col >= 9)
    {
        uint rawPctX100 = uint(clamp(int(floor(saturate(rawInputAPL) * 10000.0 + 0.5)), 0, 10000));
        ch = OSD_FormatPercentCell(rawPctX100, col);
    }
    else if (row == 1 && col >= 9)
    {
        uint outPctX100 = uint(clamp(int(floor(saturate(outputAPL) * 10000.0 + 0.5)), 0, 10000));
        ch = OSD_FormatPercentCell(outPctX100, col);
    }
    else if (row == 2 && col >= 11)
    {
        uint nitDisplay = uint(clamp(int(floor(max(maxSceneNits, 0.0) + 0.5)), 0, 99999));
        ch = OSD_FormatUint5Cell(nitDisplay, col);
    }
    else if (row == 3 && col >= 11)
    {
        int modeIdx = clamp(inputMode, 0, 3);
        ch = OSD_MODES[modeIdx * 5 + (col - 11)];
    }
    else if (row == 4 && col >= 11)
    {
        int metricIdx = clamp(APLMetricMode, 0, 2);
        ch = OSD_METRICS[metricIdx * 5 + (col - 11)];
    }

    return ch;
}

// Returns premultiplied RGBA (rgb = premultiplied overlay color, a = coverage/darken alpha)
// so both HDR DrawStatsOverlay and SDR hardware-blended PS_SDR_OSD produce identical output.
float4 ComputeStatsOverlayBlend(float2 texcoord, float rawInputAPL, float outputAPL, float maxSceneNits, int inputMode)
{
    float4 result = 0.0.xxxx;

    float aspect = ReShade::ScreenSize.x / ReShade::ScreenSize.y;
    float invAspect = 1.0 / max(aspect, 1e-6);

    float glyphH = 0.022;
    float glyphW = glyphH * 0.72 * invAspect;
    float cellStepX = glyphW * 1.28;
    float cellStepY = glyphH * 1.32;

    float totalW = cellStepX * 15.0 + glyphW;
    int osdRows = (APLMetricMode != 0) ? 5 : 4;
    float totalH = cellStepY * float(osdRows - 1) + glyphH;

    float right = 1.0 - 0.016;
    float left = right - totalW;
    float top = 0.034;
    float bottom = top + totalH;

    float padX = glyphW * 0.65;
    float padY = glyphH * 0.28;

    if (texcoord.x >= left - padX && texcoord.x <= right + padX && texcoord.y >= top - padY && texcoord.y <= bottom + padY)
    {
        float bgAlpha = 0.18 * OSDBrightness;
        result = float4(0.0.xxx, bgAlpha);

        float2 local = texcoord - float2(left, top);
        int row = int(floor(local.y / cellStepY));
        int col = int(floor(local.x / cellStepX));
        float2 cellUV = float2(
            (local.x - float(col) * cellStepX) / glyphW,
            (local.y - float(row) * cellStepY) / glyphH
        );

        if (row >= 0 && row < osdRows && col >= 0 && col < 16 &&
            cellUV.x >= 0.0 && cellUV.x < 1.0 && cellUV.y >= 0.0 && cellUV.y < 1.0)
        {
            int ch = OSD_GetCellChar(row, col, rawInputAPL, outputAPL, maxSceneNits, inputMode);
            int gx = clamp(int(cellUV.x * 3.0), 0, 2);
            int gy = clamp(int((1.0 - cellUV.y) * 5.0), 0, 4);
            float glyphMask = float((OSD_GLYPHS[ch] >> uint(gx + gy * 3)) & 1u);

            float3 rowColor = (row == 0) ? float3(0.30, 1.00, 0.30)
                            : ((row == 1) ? float3(1.00, 0.90, 0.18)
                            : ((row == 2) ? float3(0.60, 0.85, 1.00)
                            : ((row == 4) ? float3(1.00, 0.70, 0.95)
                            : ((inputMode >= APL_MODE_SDR) ? float3(1.00, 0.45, 0.35) : float3(0.85, 0.85, 0.85)))));
            rowColor *= OSDBrightness;

            result = float4(rowColor * glyphMask, lerp(bgAlpha, 1.0, glyphMask));
        }
    }

    return result;
}

float3 DrawStatsOverlay(float2 texcoord, float3 sceneColor, float rawInputAPL, float outputAPL, float maxSceneNits, int inputMode)
{
    float4 overlay = ComputeStatsOverlayBlend(texcoord, rawInputAPL, outputAPL, maxSceneNits, inputMode);
    return sceneColor * (1.0 - overlay.a) + overlay.rgb;
}


// ============================================================================
// 9. HIGHLIGHT DETAIL RECOVERY PASSES (PASS 5)
// ============================================================================

// Pass 5: half-resolution fused PQ extract + separable groupshared bilateral filter for highlight detail recovery.
#define APL_HL_HALO 24

float ComputeHighlightDetailSourceKneePQ(float4 boostParams)
{
    float boostedKneePQ = saturate(boostParams.b) * boostParams.g + PQ_BLACK;
    float sourceKneeNits = (PQToLinearScalar(boostedKneePQ) * 10000.0) / max(boostParams.r, 1.0);
    return NitsToPQ(sourceKneeNits);
}

float HL_ExtractPQAt(int hx, int hy, bool isPQ)
{
    int2 pHalf = clamp(int2(hx, hy), int2(0, 0), int2(APL_HL_WIDTH - 1, APL_HL_HEIGHT - 1));
    int2 pFull = min(pHalf * 2, int2(BUFFER_WIDTH - 1, BUFFER_HEIGHT - 1));
    float3 color = tex2Dfetch(ReShade::BackBuffer, pFull).rgb;
    float sceneNits = isPQ
        ? max(GetLuma2020(PQFrameLUT_ToNits(color)), 0.0)
        : max(GetLuma709(color) * SIGNAL_REFERENCE_NITS, 0.0);
    return NitsToPQ(sceneNits);
}

groupshared float HL_TileRow[128 + APL_HL_HALO * 2];
groupshared float HL_SourceKneePQ_H;

[shader("compute")]
void CS_HL_ExtractAndBilateralH(uint3 groupID : SV_GroupID, uint3 threadID : SV_GroupThreadID)
{
    if (!IsEOTFBoostActive() || !EnableHighlightDetailRecovery || HIGHLIGHT_DETAIL_RECOVERY <= 1e-4 || BoostRollOff <= 0.0)
        return;

    float4 boostParams = tex2Dfetch(SamplerBoostParams, int2(0, 0));
    if (!IsHighlightDetailActive(boostParams))
        return;

    int lx = int(threadID.x);
    int groupBaseX = int(groupID.x) * 128;
    int groupBaseY = int(groupID.y) * 4;
    int hx = groupBaseX + lx;

    bool isPQ = (ResolveEffectiveAPLInputMode() == APL_MODE_PQ);
    float sigmaR = max(HIGHLIGHT_DETAIL_EDGE_SIGMA, 0.005);
    float stepHalf = max(HIGHLIGHT_DETAIL_RADIUS, 0.5) * 0.85;
    int maxOff = min(max(1, int(round(7.0 * stepHalf))), APL_HL_HALO);
    const float inv2S2Log2 = 0.05888551; // 0.5 * log2(e) / (3.5 * 3.5)
    float inv2R2Log2 = 0.72134752 / (sigmaR * sigmaR);
    int sIdx = APL_HL_HALO + lx;

    if (lx == 0)
        HL_SourceKneePQ_H = ComputeHighlightDetailSourceKneePQ(boostParams);
    barrier();

    float hThresh = HL_SourceKneePQ_H - 3.0 * sigmaR;

    [loop]
    for (int rowOffset = 0; rowOffset < 4; ++rowOffset)
    {
        int hy = groupBaseY + rowOffset;

        float centerPQ = 0.0;
        if (hy < APL_HL_HEIGHT)
        {
            centerPQ = HL_ExtractPQAt(hx, hy, isPQ);
            HL_TileRow[sIdx] = centerPQ;
        }
        // Load both halos alongside the center: no per-row atomic or intermediate barriers.
        if (hy < APL_HL_HEIGHT && lx < maxOff)
        {
            HL_TileRow[APL_HL_HALO - 1 - lx] = HL_ExtractPQAt(groupBaseX - 1 - lx, hy, isPQ);
            HL_TileRow[APL_HL_HALO + 128 + lx] = HL_ExtractPQAt(groupBaseX + 128 + lx, hy, isPQ);
        }
        barrier();

        if (hy < APL_HL_HEIGHT && hx < APL_HL_WIDTH)
        {
            float outPQ = centerPQ;
            if (centerPQ >= hThresh)
            {
                float sumVal = centerPQ;
                float sumW = 1.0;
                [unroll]
                for (int k = 1; k <= 7; ++k)
                {
                    int off = min(max(1, int(round(float(k) * stepHalf))), APL_HL_HALO);
                    float spatialTerm = float(k * k) * inv2S2Log2;

                    float sPos = HL_TileRow[sIdx + off];
                    float dPos = sPos - centerPQ;
                    float wPos = exp2(-spatialTerm - (dPos * dPos) * inv2R2Log2);
                    sumVal += sPos * wPos;
                    sumW += wPos;

                    float sNeg = HL_TileRow[sIdx - off];
                    float dNeg = sNeg - centerPQ;
                    float wNeg = exp2(-spatialTerm - (dNeg * dNeg) * inv2R2Log2);
                    sumVal += sNeg * wNeg;
                    sumW += wNeg;
                }
                outPQ = sumVal / sumW;
            }

            tex2Dstore(StorageHLPQ_B, int2(hx, hy), outPQ);
        }
        // Finish shared row reads before any lane overwrites the next row.
        barrier();
    }
}

groupshared float HL_TileCol[(128 + APL_HL_HALO * 2) * 16];
groupshared uint HL_TileHasBright;
groupshared float HL_SourceKneePQ_V;

[shader("compute")]
void CS_HL_BilateralV(uint3 groupID : SV_GroupID, uint3 threadID : SV_GroupThreadID)
{
    if (!IsEOTFBoostActive() || !EnableHighlightDetailRecovery || HIGHLIGHT_DETAIL_RECOVERY <= 1e-4 || BoostRollOff <= 0.0)
        return;

    float4 boostParams = tex2Dfetch(SamplerBoostParams, int2(0, 0));
    if (!IsHighlightDetailActive(boostParams))
        return;

    int tx = int(threadID.x);
    int ty = int(threadID.y);
    int groupBaseX = int(groupID.x) * 16;
    int groupBaseY = int(groupID.y) * 128;
    int hx = groupBaseX + tx;
    int clampedX = min(hx, APL_HL_WIDTH - 1);

    float sigmaR = max(HIGHLIGHT_DETAIL_EDGE_SIGMA, 0.005);
    float stepHalf = max(HIGHLIGHT_DETAIL_RADIUS, 0.5) * 0.85;
    int maxOff = min(max(1, int(round(7.0 * stepHalf))), APL_HL_HALO);

    if (tx == 0 && ty == 0)
    {
        HL_TileHasBright = 0u;
        HL_SourceKneePQ_V = ComputeHighlightDetailSourceKneePQ(boostParams);
    }
    barrier();

    float vThresh = HL_SourceKneePQ_V - 0.015;
    bool hasBright = false;

    [unroll]
    for (int r = 0; r < 8; ++r)
    {
        int ly = ty + r * 16;
        int hy = groupBaseY + ly;
        float v = tex2Dfetch(SamplerHLPQ_B, int2(clampedX, min(hy, APL_HL_HEIGHT - 1))).r;
        HL_TileCol[(APL_HL_HALO + ly) * 16 + tx] = v;
        if (hx < APL_HL_WIDTH && hy < APL_HL_HEIGHT && v >= vThresh)
            hasBright = true;
    }
    if (hasBright)
        atomicOr(HL_TileHasBright, 1u);
    barrier();

    if (HL_TileHasBright != 0u)
    {
        for (int h = ty; h < maxOff; h += 16)
        {
            int hyTop = max(groupBaseY - 1 - h, 0);
            int hyBot = min(groupBaseY + 128 + h, APL_HL_HEIGHT - 1);
            HL_TileCol[(APL_HL_HALO - 1 - h) * 16 + tx] = tex2Dfetch(SamplerHLPQ_B, int2(clampedX, hyTop)).r;
            HL_TileCol[(APL_HL_HALO + 128 + h) * 16 + tx] = tex2Dfetch(SamplerHLPQ_B, int2(clampedX, hyBot)).r;
        }
    }
    barrier();

    if (hx >= APL_HL_WIDTH)
        return;

    const float inv2S2Log2 = 0.05888551; // 0.5 * log2(e) / (3.5 * 3.5)
    float inv2R2Log2 = 0.72134752 / (sigmaR * sigmaR);

    [unroll]
    for (int r = 0; r < 8; ++r)
    {
        int ly = ty + r * 16;
        int hy = groupBaseY + ly;
        if (hy < APL_HL_HEIGHT)
        {
            int sy = APL_HL_HALO + ly;
            float centerPQ = HL_TileCol[sy * 16 + tx];
            float outPQ = centerPQ;

            if (centerPQ >= vThresh)
            {
                float sumVal = centerPQ;
                float sumW = 1.0;
                [unroll]
                for (int k = 1; k <= 7; ++k)
                {
                    int off = min(max(1, int(round(float(k) * stepHalf))), APL_HL_HALO);
                    float spatialTerm = float(k * k) * inv2S2Log2;

                    float sPos = HL_TileCol[(sy + off) * 16 + tx];
                    float dPos = sPos - centerPQ;
                    float wPos = exp2(-spatialTerm - (dPos * dPos) * inv2R2Log2);
                    sumVal += sPos * wPos;
                    sumW += wPos;

                    float sNeg = HL_TileCol[(sy - off) * 16 + tx];
                    float dNeg = sNeg - centerPQ;
                    float wNeg = exp2(-spatialTerm - (dNeg * dNeg) * inv2R2Log2);
                    sumVal += sNeg * wNeg;
                    sumW += wNeg;
                }
                outPQ = sumVal / sumW;
            }

            tex2Dstore(StorageHLPQ_A, int2(hx, hy), outPQ);
        }
    }
}



// ============================================================================
// 10. MAIN OUTPUT PASS, OPTIONAL GRAPH PASSES & TECHNIQUE
// ============================================================================

#if HDR_PIPELINE_COMPILED
// Lightweight 2D HDR-trained D4-invariant neural sharpener (HDR Fast: 9->4->4->1, 56 FMAs).
// Runs fused inside PS_MainPass under a screen-wide uniform [branch] (zero overhead when disabled).
float4 NeuralPReLU4(float4 v, float4 a)
{
    return (v >= 0.0.xxxx) ? v : (v * a);
}

// 0-pow, 0-sqrt ST.2084 PQ [0, 1] -> Linear [0, 1] rational fit via u^4 (used only in scRGB mode).
float NeuralFastPQToLinear(float pq)
{
    float v = saturate(pq);
    float u = max(0.0, (v * (1.811813 + v * (8.965278 + v * 1.185166))) / (1.0 + v * (27.571310 - v * 16.625550)));
    float u2 = u * u;
    return u2 * u2;
}

float RunNeuralSharpenHDRFast(
    float f0, float f1, float f2, float f3, float f4,
    float f5, float f6, float f7, float f8)
{
    // Layer 1: 9 D4-invariant features -> 4 (9 float4 FMAs, 1 float4 register)
    float4 L1 = float4(-0.010301339, -0.040906064, -0.000712357, 0.063982598);
    L1 += f0 * float4(-0.057368997, -0.469800442, -0.090089984, 0.139405906);
    L1 += f1 * float4(-3.294997454, 1.936365843, 0.043172859, -3.357214451);
    L1 += f2 * float4(-1.922303915, 1.538952827, 1.354675651, -2.099529743);
    L1 += f3 * float4(-2.677897692, 1.607025027, 1.721893311, -0.681576014);
    L1 += f4 * float4(0.580526888, 0.944480002, 1.072556257, 0.150558069);
    L1 += f5 * float4(-0.778412998, 1.281428695, 1.165456057, 0.843372107);
    L1 += f6 * float4(0.751845956, -0.029736774, 0.859414458, -2.032013416);
    L1 += f7 * float4(-0.812833071, 1.458263159, 0.951420069, 3.205245495);
    L1 += f8 * float4(-2.359085083, -0.338601142, 0.224765837, 4.947263718);
    L1 = NeuralPReLU4(L1, float4(-1.209046483, -0.546719849, -0.179252788, -0.478329062));

    // Layer 2: 4 -> 4 (4 float4 FMAs, 1 float4 register)
    float4 L2 = float4(0.022662878, 0.063986875, -0.181786254, -0.045692250);
    L2 += L1.x * float4(1.139981031, -0.212123394, -0.564447761, -1.033549786);
    L2 += L1.y * float4(-0.515334785, -0.643291175, -0.996764004, -0.367121935);
    L2 += L1.z * float4(-1.506982327, -0.567550302, 0.409282655, 0.643486917);
    L2 += L1.w * float4(-0.588584960, -0.869717538, 1.063309431, 1.027972460);
    L2 = NeuralPReLU4(L2, float4(-0.000004693, 0.000000000, -0.000035866, 0.000001998));

    // Layer 3: 4 -> 1 (1 float4 mul + sum)
    float4 outAcc = L2 * float4(-0.601517379, 0.000000000, -0.350183696, 0.326832771);
    return -0.000004762 + (outAcc.x + outAcc.y) + (outAcc.z + outAcc.w);
}

// Monotonic silhouette classifier combining four-cell diagonal coherence,
// normalized Sobel edge energy via the exact parallelogram identity
// (gx^2 + gy^2 = 2 * (sumA^2 + sumB^2), reusing sumA/sumB from agreement),
// and gradient sign agreement (rejects 1-px peaks, ridges, and fine texture).
float NeuralAntiHaloEdgeMask(float p0, float p1, float p2, float p3, float p4,
                             float p5, float p6, float p7, float p8, float localRange)
{
    float4 a = float4(p4 - p0, p5 - p1, p7 - p3, p8 - p4);
    float4 b = float4(p1 - p3, p2 - p4, p4 - p6, p5 - p7);

    float aa = dot(a, a);
    float bb = dot(b, b);
    float ab2 = 2.0 * dot(a, b);
    float trace = aa + bb;
    float diff = aa - bb;
    float coherence2 = saturate((diff * diff + ab2 * ab2) / max(trace * trace, 2.5e-13));

    const float4 ones = float4(1.0, 1.0, 1.0, 1.0);
    float sumA = dot(a, ones);
    float sumB = dot(b, ones);
    float agreement = saturate(max(abs(sumA), abs(sumB)) /
                               max(dot(max(abs(a), abs(b)), ones), 5e-7));

    float edgeEnergy = (sumA * sumA + sumB * sumB) / max(8.0 * localRange * localRange, 1.25e-13);

    return smoothstep(0.45, 0.85, max(coherence2, edgeEnergy)) *
           smoothstep(0.65, 0.90, agreement) *
           smoothstep(0.008, 0.016, localRange);
}

// Fast perceptual saturation proxy (0 = neutral gray, higher = vivid chroma).
// Zero matrix multiplies, zero pow() calls, zero extra texture fetches.
float NeuralPerceptualPQSat(float3 origColor, int inputMode)
{
    float3 c = (inputMode == APL_MODE_PQ) ? saturate(origColor) : max(origColor, 0.0.xxx);
    float cMax = max(c.r, max(c.g, c.b));
    float cMin = min(c.r, min(c.g, c.b));
    if (inputMode == APL_MODE_PQ)
        return (cMax - cMin) / max(cMax, 1e-4);

    float r = (cMax > 1e-6) ? (cMin / cMax) : 1.0;
    return 0.72 * (1.0 - sqrt(sqrt(r)));
}

float3 ApplyNeuralSharpenHDRFast(float3 origColor, float2 uv, int inputMode, float sharpenIntensity, out float appliedDeltaPQ)
{
    const float px = BUFFER_RCP_WIDTH;
    const float py = BUFFER_RCP_HEIGHT;
    float xL = uv.x - px;
    float xR = uv.x + px;
    float yT = uv.y - py;
    float yB = uv.y + py;

    float p0, p1, p2, p3, p4, p5, p6, p7, p8;
    [branch]
    if (inputMode == APL_MODE_PQ)
    {
        p4 = GetLuma2020(saturate(origColor));
        p0 = GetLuma2020(saturate(tex2Dlod(SamplerBackBufferPoint, float4(xL,   yT,   0.0, 0.0)).rgb));
        p1 = GetLuma2020(saturate(tex2Dlod(SamplerBackBufferPoint, float4(uv.x, yT,   0.0, 0.0)).rgb));
        p2 = GetLuma2020(saturate(tex2Dlod(SamplerBackBufferPoint, float4(xR,   yT,   0.0, 0.0)).rgb));
        p3 = GetLuma2020(saturate(tex2Dlod(SamplerBackBufferPoint, float4(xL,   uv.y, 0.0, 0.0)).rgb));
        p5 = GetLuma2020(saturate(tex2Dlod(SamplerBackBufferPoint, float4(xR,   uv.y, 0.0, 0.0)).rgb));
        p6 = GetLuma2020(saturate(tex2Dlod(SamplerBackBufferPoint, float4(xL,   yB,   0.0, 0.0)).rgb));
        p7 = GetLuma2020(saturate(tex2Dlod(SamplerBackBufferPoint, float4(uv.x, yB,   0.0, 0.0)).rgb));
        p8 = GetLuma2020(saturate(tex2Dlod(SamplerBackBufferPoint, float4(xR,   yB,   0.0, 0.0)).rgb));
    }
    else
    {
        float scrgbScale = max(SIGNAL_REFERENCE_NITS, 1.0) * 0.0001;
        p4 = NeuralFastLinearToPQ(max(GetLuma709(origColor), 0.0) * scrgbScale);
        p0 = NeuralFastLinearToPQ(max(GetLuma709(tex2Dlod(SamplerBackBufferPoint, float4(xL,   yT,   0.0, 0.0)).rgb), 0.0) * scrgbScale);
        p1 = NeuralFastLinearToPQ(max(GetLuma709(tex2Dlod(SamplerBackBufferPoint, float4(uv.x, yT,   0.0, 0.0)).rgb), 0.0) * scrgbScale);
        p2 = NeuralFastLinearToPQ(max(GetLuma709(tex2Dlod(SamplerBackBufferPoint, float4(xR,   yT,   0.0, 0.0)).rgb), 0.0) * scrgbScale);
        p3 = NeuralFastLinearToPQ(max(GetLuma709(tex2Dlod(SamplerBackBufferPoint, float4(xL,   uv.y, 0.0, 0.0)).rgb), 0.0) * scrgbScale);
        p5 = NeuralFastLinearToPQ(max(GetLuma709(tex2Dlod(SamplerBackBufferPoint, float4(xR,   uv.y, 0.0, 0.0)).rgb), 0.0) * scrgbScale);
        p6 = NeuralFastLinearToPQ(max(GetLuma709(tex2Dlod(SamplerBackBufferPoint, float4(xL,   yB,   0.0, 0.0)).rgb), 0.0) * scrgbScale);
        p7 = NeuralFastLinearToPQ(max(GetLuma709(tex2Dlod(SamplerBackBufferPoint, float4(uv.x, yB,   0.0, 0.0)).rgb), 0.0) * scrgbScale);
        p8 = NeuralFastLinearToPQ(max(GetLuma709(tex2Dlod(SamplerBackBufferPoint, float4(xR,   yB,   0.0, 0.0)).rgb), 0.0) * scrgbScale);
    }

    float maxCross = max(max(p1, p7), max(p3, p5));
    float minCross = min(min(p1, p7), min(p3, p5));
    float maxDiag  = max(max(p0, p2), max(p6, p8));
    float minDiag  = min(min(p0, p2), min(p6, p8));

    // Flat-patch OLED black/sky fade + HDR high-contrast aliasing & 1-px firefly protection.
    float hi = max(max(maxCross, maxDiag), p4);
    float lo = min(min(minCross, minDiag), p4);
    float range3x3 = hi - lo;
    float flatMask = saturate((range3x3 - 0.00050) * (1.0 / (0.00250 - 0.00050)));

    float aliasingSignal  = saturate(((maxCross - minCross) - 0.18) * 5.0);
    float spikeIntensity  = max(max(0.0, p4 - maxCross), max(0.0, minCross - p4));
    float fireflySignal   = saturate((spikeIntensity - 0.075) * 8.0);
    float suppressionMask = 1.0 - saturate(aliasingSignal + fireflySignal);

    // Exact D4-invariant 9-tap features reusing maxCross/minCross/maxDiag/minDiag.
    float avgCrossDiff = 0.25 * ((p1 + p7) + (p3 + p5)) - p4;
    float avgDiagDiff  = 0.25 * ((p0 + p8) + (p2 + p6)) - p4;
    float anisoHV      = 0.5  * abs((p1 + p7) - (p3 + p5));
    float anisoDiag    = 0.5  * abs((p0 + p8) - (p2 + p6));

    float rawResidual = RunNeuralSharpenHDRFast(
        p4,
        avgCrossDiff,    avgDiagDiff,
        maxCross - p4,   minCross - p4,
        maxDiag  - p4,   minDiag  - p4,
        anisoHV,         anisoDiag);

    float delta = clamp(rawResidual, -0.5, 0.5) * 0.22 * flatMask * suppressionMask * sharpenIntensity;

    // Perceptual anti-halo protection:
    // Evaluates the cheap chroma-masked luminance gate FIRST so vivid mid-bright
    // pixels skip NeuralAntiHaloEdgeMask completely (0.36-0.52 PQ for grays/skies,
    // 0.54-0.70 PQ for vivid colors; constant 0.16 span -> division-free * 6.25).
    [branch]
    if (hi > 0.36 && range3x3 > 0.008 && delta != 0.0)
    {
        float chromaMask = smoothstep(0.10, 0.32, NeuralPerceptualPQSat(origColor, inputMode));
        float tLum = saturate((hi - (0.36 + 0.18 * chromaMask)) * 6.25);
        if (tLum > 0.0)
        {
            float lumGate = tLum * tLum * (3.0 - 2.0 * tLum);
            float haloVis = NeuralAntiHaloEdgeMask(p0, p1, p2, p3, p4, p5, p6, p7, p8, range3x3) * lumGate;
            float bounded = clamp(delta, lo - p4, hi - p4);
            delta = lerp(delta, bounded, haloVis) * (1.0 - haloVis);
        }
    }

    [branch]
    if (inputMode == APL_MODE_PQ)
    {
        float3 blackGuard = (delta > 0.0) ? saturate(origColor * 32.0) : 1.0.xxx;
        appliedDeltaPQ = (delta > 0.0) ? (delta * saturate(p4 * 32.0)) : delta;
        return saturate(origColor + delta * blackGuard);
    }
    else
    {
        float blackGuard = (delta > 0.0) ? saturate(p4 * 50.0) : 1.0;
        appliedDeltaPQ = delta * blackGuard;
        float yOld = NeuralFastPQToLinear(p4);
        float yNew = NeuralFastPQToLinear(saturate(p4 + appliedDeltaPQ));
        float ratio = (yOld > 1e-7) ? clamp(yNew / yOld, 0.0, 4.0) : 1.0;
        return origColor * ratio;
    }
}
#endif

// Cull the fullscreen triangle off-screen when boost, sharpening, OSD, saturation, LUT, and graph are all inactive.
// Also hoists per-frame APL, boost parameters, linear roll-off knee, and motion-boosted sharpening intensity out of PS_MainPass.
void VS_MainPass(
    in uint id : SV_VertexID,
    out float4 position : SV_Position,
    out float2 texcoord : TEXCOORD0,
    out float4 outBoostParams : TEXCOORD1,
    out float4 outMainMeta : TEXCOORD2,
    out nointerpolation float outSharpenIntensity : TEXCOORD3,
    out nointerpolation float4 outRolloffMeta : TEXCOORD4)
{
    bool shaderActive = IsShaderActiveForInputMode();
    bool boostActive = EnableEOTFBoost && shaderActive;

    float4 aplData = 0.0.xxxx;
    float4 boostParams = float4(1.0, 0.0, 1.0, 0.0);
    float boostedKneeNits = 0.0;
    float sourceKneePQ = 1.0;

    if (boostActive)
    {
        aplData = tex2Dlod(SamplerAPL, float4(0.5, 0.5, 0.0, 0.0));
        if (aplData.a > 1e-6)
        {
            boostParams = tex2Dlod(SamplerBoostParams, float4(0.5, 0.5, 0.0, 0.0));
            if (boostParams.g > 0.0)
            {
                float kneePQ = saturate(saturate(boostParams.b) * boostParams.g + PQ_BLACK);
                boostedKneeNits = PQToLinearScalar(kneePQ) * 10000.0;
                sourceKneePQ = NitsToPQ(boostedKneeNits / max(boostParams.r, 1.0));
            }
        }
    }

    float effectiveSharpenIntensity = 0.0;
#if HDR_PIPELINE_COMPILED
    if (shaderActive && EnableNeuralSharpen)
    {
        effectiveSharpenIntensity = NeuralSharpenIntensity;
        if (NeuralSharpenMotionBoost > 0.0001)
        {
            float motionFactor = saturate(tex2Dlod(SamplerNeuralMotionState, float4(0.125, 0.5, 0.0, 0.0)).r);
            effectiveSharpenIntensity += NeuralSharpenMotionBoost * motionFactor;
        }
    }
#endif

    bool needsMainPass = ShowOSD;
    if (shaderActive)
    {
        needsMainPass = needsMainPass
            || (boostActive && aplData.a > 1e-6)
            || (effectiveSharpenIntensity > 0.0001)
            || (HDRSaturationPercent != 100)
            || IsNearBlackLiftActive();
#if PQHDRLUT_ENABLE
        needsMainPass = needsMainPass || EnablePQHDRLUT;
#endif
#if ENABLE_APL_GRAPH
        needsMainPass = needsMainPass || ShowAPLGraph;
#endif
    }

    outBoostParams = boostParams;
    outMainMeta = float4(aplData.g, aplData.a, boostedKneeNits, sourceKneePQ);
    outSharpenIntensity = effectiveSharpenIntensity;
    float kneeStart = saturate(boostParams.b);
    float shoulderSpan = max(1.0 - kneeStart, 1e-6);
    float compressionSpan = max(boostParams.a, 1e-6);
    float shoulderPower = max(shoulderSpan / compressionSpan, 1.0);
    outRolloffMeta = float4(kneeStart, shoulderSpan, compressionSpan, shoulderPower);

    if (!needsMainPass)
    {
        texcoord = 0.0.xx;
        position = float4(-2.0, -2.0, 0.0, 1.0);
        return;
    }

    texcoord.x = (id == 2) ? 2.0 : 0.0;
    texcoord.y = (id == 1) ? 2.0 : 0.0;
    position = float4(texcoord * float2(2.0, -2.0) + float2(-1.0, 1.0), 0.0, 1.0);
}

// Pass 6: apply optional HDR neural sharpening, boost, highlight detail recovery, and saturation, calibrate, then draw OSD/graph.
float4 PS_MainPass(
    float4 vpos : SV_Position,
    float2 texcoord : TEXCOORD0,
    float4 boostParams : TEXCOORD1,
    float4 mainMeta : TEXCOORD2,
    nointerpolation float sharpenIntensity : TEXCOORD3,
    nointerpolation float4 rolloffMeta : TEXCOORD4) : SV_Target
{
    float3 color = tex2Dlod(SamplerBackBufferPoint, float4(texcoord, 0.0, 0.0)).rgb;
    int inputMode = ResolveEffectiveAPLInputMode();
    bool shaderActive = (inputMode < APL_MODE_SDR);
    bool boostActive = EnableEOTFBoost && shaderActive;
    float sharpenDeltaPQ = 0.0;
    float3 finalColor = color;

    if (shaderActive)
    {
#if HDR_PIPELINE_COMPILED
        [branch]
        if (sharpenIntensity > 0.0001)
            color = ApplyNeuralSharpenHDRFast(color, texcoord, inputMode, sharpenIntensity, sharpenDeltaPQ);
#endif

        if (boostActive && mainMeta.y > 1e-6)
        {
            int2 pixelCoord = clamp(int2(vpos.xy), int2(0, 0), int2(BUFFER_WIDTH - 1, BUFFER_HEIGHT - 1));
            finalColor = ApplyBoostAndHDRSaturation(color, sharpenDeltaPQ, boostParams, mainMeta.z, mainMeta.w, pixelCoord, rolloffMeta);
        }
        else
        {
            finalColor = HDRSaturationBuffer(color);
        }

        finalColor = ApplyNearBlackLift(finalColor);

#if PQHDRLUT_ENABLE
        if (EnablePQHDRLUT)
            finalColor = PQHDRLUT_Apply(finalColor);
#endif
    }

    if (ShowOSD)
    {
        float rawInputAPL = 0.0;
        float outputAPL = 0.0;
        float currentMaxSceneNits = 0.0;
        if (shaderActive)
        {
            float4 instantData = tex2Dlod(SamplerAPLInstant, float4(0.5, 0.5, 0.0, 0.0));
            rawInputAPL = saturate(instantData.r);
            outputAPL = boostActive ? saturate(mainMeta.x) : rawInputAPL;
            currentMaxSceneNits = max(instantData.g, 0.0);
        }
        finalColor = DrawStatsOverlay(
            texcoord,
            finalColor,
            rawInputAPL,
            outputAPL,
            currentMaxSceneNits,
            inputMode
        );
    }

#if ENABLE_APL_GRAPH


    if (shaderActive && ShowAPLGraph)
        finalColor = DrawAPLGraphOverlay(texcoord, finalColor);
#endif

    return float4(finalColor, 1.0);
}

#if ENABLE_APL_GRAPH


// Solve one fixed operating point for the standard APL graph.
float ComputeAPLGraphLiveOperatingPoint(float rawAPLPercent)
{
    return SolveUniformSceneDisplayAPL(saturate(rawAPLPercent * 0.01));
}

float4 PS_CalcGraphParams(float4 vpos : SV_Position, float2 texcoord : TexCoord) : SV_Target
{
    if (!IsShaderActiveForInputMode() || !ShowAPLGraph)
        return 0.0.xxxx;

    float graphAxisMaxNits = clamp(GraphAxisMaxNits, 1.0, 10000.0);
    float graphAxisMaxPQ = GraphUsePQSpace ? max(NitsToPQ(graphAxisMaxNits), 1e-6) : 0.0;

    if (GraphUseFullFieldWindowProjection)
    {
        return float4(0.0, 0.0, graphAxisMaxPQ, 0.0);
    }

    float graphRawAPLPercent = clamp(GraphAPLIndex, 0.0, 100.0);
    float graphClosedLoopAPL = ComputeAPLGraphLiveOperatingPoint(graphRawAPLPercent);
    float graphClosedLoopAPLPercent = graphClosedLoopAPL * 100.0;
    float maxMeasuredNits = GetAPLMaxMeasuredNits(graphClosedLoopAPLPercent);


    return float4(graphClosedLoopAPLPercent, maxMeasuredNits, graphAxisMaxPQ, 0.0);
}


float4 ComputeAPLGraphLiveProjection(float displayAPL, float maxMeasuredNits, float inputNits)
{
    float safeInputNits = max(inputNits, 0.0);
    float remappedSignalNits = safeInputNits;

    if (EnableEOTFBoost && displayAPL > 1e-6)
    {
        float sceneLogGain = ComputeSceneLogGainFromAPL(displayAPL);
        float4 liveBoostParams = ComputeBoostRolloffParamsFromSceneLogGain(sceneLogGain);
        remappedSignalNits = ComputePostBoostNitsForSample(
            safeInputNits,
            safeInputNits,
            liveBoostParams
        );
    }

    float displayAPLPercent = displayAPL * 100.0;
    float predictedMeasuredOutputNits = SampleCorrectedOutputNitsForAPL(
        displayAPLPercent,
        remappedSignalNits,
        maxMeasuredNits
    );

    return float4(remappedSignalNits, predictedMeasuredOutputNits, displayAPL, 1.0);
}


// Graph pass: compute live-equivalent projection at each x sample.
float4 PS_CalcGraphProjection(float4 vpos : SV_Position, float2 texcoord : TexCoord) : SV_Target
{
    if (!IsShaderActiveForInputMode() || !ShowAPLGraph)
        return 0.0.xxxx;

    int sampleIndex = min(int(vpos.x), GRAPH_CURVE_SAMPLES - 1);
    float t = float(sampleIndex) / float(GRAPH_CURVE_SAMPLES - 1);

    float graphAxisMaxNits = clamp(GraphAxisMaxNits, 1.0, 10000.0);
    float4 graphParams = tex2Dlod(SamplerGraphParams, float4(0.5, 0.5, 0.0, 0.0));
    float graphAxisMaxPQ = GraphUsePQSpace ? max(graphParams.b, 1e-6) : 0.0;
    float inputNits = GraphSampleNitsFromFraction(t, graphAxisMaxNits, graphAxisMaxPQ);
    float limitedInputNits = ApplyGraphInputSignalLimitNits(inputNits);

    if (GraphUseFullFieldWindowProjection)
        return ComputeFullFieldLiveProjectionByMode(GraphProjectionWindowSize, limitedInputNits);

    float graphClosedLoopAPL = saturate(graphParams.r * 0.01);
    float graphMaxMeasuredNits = max(graphParams.g, 0.0);
    return ComputeAPLGraphLiveProjection(graphClosedLoopAPL, graphMaxMeasuredNits, limitedInputNits);
}


// Graph pass: build grid, tick, and identity-line segments.
float4 PS_CalcGraphLines(float4 vpos : SV_Position, float2 texcoord : TexCoord) : SV_Target
{
    if (!IsShaderActiveForInputMode() || !ShowAPLGraph)
        return float4(-1.0, -1.0, -1.0, -1.0);

    int idx = int(vpos.x);

    float aspect       = ReShade::ScreenSize.x / ReShade::ScreenSize.y;
    float2 graphPos    = float2(0.055 * aspect, 0.48);
    float2 graphSize   = float2(0.43  * aspect, 0.44);
    float  tickLen     = graphSize.y * 0.018;

    float graphAxisMaxNits = clamp(GraphAxisMaxNits, 1.0, 10000.0);
    float4 graphParams     = tex2Dlod(SamplerGraphParams, float4(0.5, 0.5, 0.0, 0.0));
    float  graphAxisMaxPQ  = GraphUsePQSpace ? max(graphParams.b, 1e-6) : 0.0;

    float2 a = 0.0, b = 0.0;

    if (idx < 9) // Vertical grid lines.
    {
        int i = idx + 1;
        float tickValue = GraphTickValueFromFractionWithPQMax(float(i) / 10.0, graphAxisMaxNits, graphAxisMaxPQ);
        a = ToGraphPointWithPQMax(graphPos, graphSize, graphAxisMaxNits, graphAxisMaxPQ, tickValue, 0.0);
        b = ToGraphPointWithPQMax(graphPos, graphSize, graphAxisMaxNits, graphAxisMaxPQ, tickValue, graphAxisMaxNits);
    }
    else if (idx < 18) // Horizontal grid lines.
    {
        int i = idx - 9 + 1;
        float tickValue = GraphTickValueFromFractionWithPQMax(float(i) / 10.0, graphAxisMaxNits, graphAxisMaxPQ);
        a = ToGraphPointWithPQMax(graphPos, graphSize, graphAxisMaxNits, graphAxisMaxPQ, 0.0,           tickValue);
        b = ToGraphPointWithPQMax(graphPos, graphSize, graphAxisMaxNits, graphAxisMaxPQ, graphAxisMaxNits, tickValue);
    }
    else if (idx < 24) // X-axis ticks.
    {
        int i = idx - 18;
        float tickValue = GraphTickValueFromFractionWithPQMax(float(i) / 5.0, graphAxisMaxNits, graphAxisMaxPQ);
        float2 xTick = ToGraphPointWithPQMax(graphPos, graphSize, graphAxisMaxNits, graphAxisMaxPQ, tickValue, 0.0);
        a = xTick + float2(0.0, -tickLen);
        b = xTick;
    }
    else if (idx < 30) // Y-axis ticks.
    {
        int i = idx - 24;
        float tickValue = GraphTickValueFromFractionWithPQMax(float(i) / 5.0, graphAxisMaxNits, graphAxisMaxPQ);
        float2 yTick = ToGraphPointWithPQMax(graphPos, graphSize, graphAxisMaxNits, graphAxisMaxPQ, 0.0, tickValue);
        a = yTick;
        b = yTick + float2(tickLen, 0.0);
    }
    else if (idx == 30) // Identity line.
    {
        a = ToGraphPointWithPQMax(graphPos, graphSize, graphAxisMaxNits, graphAxisMaxPQ, 0.0,             0.0);
        b = ToGraphPointWithPQMax(graphPos, graphSize, graphAxisMaxNits, graphAxisMaxPQ, graphAxisMaxNits, graphAxisMaxNits);
    }
    else
    {
        return float4(-1.0, -1.0, -1.0, -1.0);
    }

    return float4(a, b);
}


// Graph pass: build screen-space curve segments.
float4 PS_CalcGraphCurves(float4 vpos : SV_Position, float2 texcoord : TexCoord) : SV_Target
{
    static const float4 SENTINEL = float4(-1.0, -1.0, -1.0, -1.0);

    if (!IsShaderActiveForInputMode() || !ShowAPLGraph)
        return SENTINEL;

    int s   = int(vpos.x);
    int row = int(vpos.y);


    if (s >= GRAPH_CURVE_SAMPLES - 1)
        return SENTINEL;


    float aspect       = ReShade::ScreenSize.x / ReShade::ScreenSize.y;
    float2 graphPos    = float2(0.055 * aspect, 0.48);
    float2 graphSize   = float2(0.43  * aspect, 0.44);
    float graphAxisMaxNits = clamp(GraphAxisMaxNits, 1.0, 10000.0);

    float4 graphParams               = tex2Dlod(SamplerGraphParams, float4(0.5, 0.5, 0.0, 0.0));
    float  graphAxisMaxPQ            = GraphUsePQSpace ? max(graphParams.b, 1e-6) : 0.0;
    float  graphRawAPLPercent        = clamp(GraphAPLIndex, 0.0, 100.0);

    bool useFF = GraphUseFullFieldWindowProjection;
    int fullFieldWindowMode = GraphProjectionWindowSize;


    float t0 = float(s)     / float(GRAPH_CURVE_SAMPLES - 1);
    float t1 = float(s + 1) / float(GRAPH_CURVE_SAMPLES - 1);
    float x0 = GraphSampleNitsFromFraction(t0, graphAxisMaxNits, graphAxisMaxPQ);
    float x1 = GraphSampleNitsFromFraction(t1, graphAxisMaxNits, graphAxisMaxPQ);

    float graphMaxMeasuredNits = useFF
        ? GetFullFieldMeasuredMaxOutputNitsByMode(fullFieldWindowMode)
        : graphParams.g;

    float4 result = SENTINEL;


    static const float invGraphSamples = 1.0 / float(GRAPH_CURVE_SAMPLES);
    float4 graphProjection0 = 0.0.xxxx;
    float4 graphProjection1 = 0.0.xxxx;

    if (row <= GCURVE_CORRECTED)
    {
        graphProjection0 = tex2Dlod(
            SamplerGraphProjection,
            float4((float(s) + 0.5) * invGraphSamples, 0.5, 0.0, 0.0)
        );
        graphProjection1 = tex2Dlod(
            SamplerGraphProjection,
            float4((float(s + 1) + 0.5) * invGraphSamples, 0.5, 0.0, 0.0)
        );
    }

    if (row == GCURVE_REMAPPED)
    {

        float y0 = graphProjection0.r;
        float y1 = graphProjection1.r;

        if (graphProjection0.a > 0.0 && graphProjection1.a > 0.0)
        {
            float2 a = ToGraphPointWithPQMax(graphPos, graphSize, graphAxisMaxNits, graphAxisMaxPQ, x0, y0);
            float2 b = ToGraphPointWithPQMax(graphPos, graphSize, graphAxisMaxNits, graphAxisMaxPQ, x1, y1);
            result = float4(a, b);
        }
    }
    else if (row == GCURVE_CORRECTED)
    {

        float y0;
        float y1;

        y0 = graphProjection0.g;
        y1 = graphProjection1.g;

        if (graphProjection0.a > 0.0 && graphProjection1.a > 0.0)
        {
            float2 a = ToGraphPointWithPQMax(graphPos, graphSize, graphAxisMaxNits, graphAxisMaxPQ, x0, y0);
            float2 b = ToGraphPointWithPQMax(graphPos, graphSize, graphAxisMaxNits, graphAxisMaxPQ, x1, y1);
            result = float4(a, b);
        }
    }
    else if (row == GCURVE_MEASURED)
    {

        float measuredMaxInputNits = useFF
            ? GetFullFieldMeasuredMaxInputNitsByMode(fullFieldWindowMode)
            : GetGraphMeasuredMaxInputNits();

        if (x0 < measuredMaxInputNits)
        {
            float mx1 = min(x1, measuredMaxInputNits);
            float y0   = ComputeGraphCurveMeasuredRawOutputNits(useFF, fullFieldWindowMode, graphRawAPLPercent, x0);
            float y1   = ComputeGraphCurveMeasuredRawOutputNits(useFF, fullFieldWindowMode, graphRawAPLPercent, mx1);
            float2 a   = ToGraphPointWithPQMax(graphPos, graphSize, graphAxisMaxNits, graphAxisMaxPQ, x0,  y0);
            float2 b   = ToGraphPointWithPQMax(graphPos, graphSize, graphAxisMaxNits, graphAxisMaxPQ, mx1, y1);
            result = float4(a, b);
        }
    }
    else
    {


        float idealReferencePeakNits = max(graphMaxMeasuredNits, 0.0);
        if (GraphShowBT2390Reference && idealReferencePeakNits > 0.0)
        {
            float lx0 = ApplyGraphInputSignalLimitNits(x0);
            float lx1 = ApplyGraphInputSignalLimitNits(x1);
            float y0  = ComputeBT2390ReferenceOutputNits(lx0, graphAxisMaxNits, idealReferencePeakNits);
            float y1  = ComputeBT2390ReferenceOutputNits(lx1, graphAxisMaxNits, idealReferencePeakNits);
            float2 a  = ToGraphPointWithPQMax(graphPos, graphSize, graphAxisMaxNits, graphAxisMaxPQ, x0, y0);
            float2 b  = ToGraphPointWithPQMax(graphPos, graphSize, graphAxisMaxNits, graphAxisMaxPQ, x1, y1);
            result = float4(a, b);
        }
    }
    return result;
}

#endif

#if !HDR_PIPELINE_COMPILED
// Lightweight SDR-only pass: strips HDR compute/bilateral passes, culls off-screen
// when the OSD is hidden, and hardware-blends the SDR OSD when visible.
void VS_SDR_OSD(in uint id : SV_VertexID, out float4 position : SV_Position, out float2 texcoord : TEXCOORD0)
{
    if (!ShowOSD)
    {
        texcoord = 0.0.xx;
        position = float4(-2.0, -2.0, 0.0, 1.0);
        return;
    }

    texcoord.x = (id == 2) ? 2.0 : 0.0;
    texcoord.y = (id == 1) ? 2.0 : 0.0;
    position = float4(texcoord * float2(2.0, -2.0) + float2(-1.0, 1.0), 0.0, 1.0);
}

float4 PS_SDR_OSD(float4 vpos : SV_Position, float2 texcoord : TEXCOORD0) : SV_Target
{
    float4 overlay = ComputeStatsOverlayBlend(texcoord, 0.0, 0.0, 0.0, APL_MODE_SDR);
    if (overlay.a <= 0.0)
        discard;
    return overlay;
}
#endif

// Technique order preserves the required histogram synchronization boundaries.
technique EOTF_Boost_1D_APL_LUT
{
#if HDR_PIPELINE_COMPILED

    pass APL_FrameSetup_And_RowHistogramClear
    {
        ComputeShader = CS_SetupAndClearAPLFullFrameRowHistograms<256, 1, 1>;
        DispatchSizeX = 1;
        DispatchSizeY = 1;
        DispatchSizeZ = 1;
        GenerateMipMaps = false;
    }


    pass APL_FullFrame_RowHistogramBuild
    {
        ComputeShader = CS_BuildAPLFullFrameRowHistogram<16, 16, 1>;
        DispatchSizeX = APL_FFH_TILE_COUNT_X;
        DispatchSizeY = APL_FFH_ROLLING_ROW_SLOTS;
        DispatchSizeZ = 1;
        GenerateMipMaps = false;
    }


    pass APL_Response_Solve_Smooth_And_Boost_Params
    {
        ComputeShader = CS_EvaluateSolveAndSmoothAPLFullFrameHistogram<256, 1, 1>;
        DispatchSizeX = 2;
        DispatchSizeY = 1;
        DispatchSizeZ = 1;
        GenerateMipMaps = false;
    }

#if ENABLE_APL_GRAPH


    pass Graph_Params
    {
        VertexShader = PostProcessVS;
        PixelShader = PS_CalcGraphParams;
        RenderTarget = TexGraphParams;
    }

    pass Graph_Projection
    {
        VertexShader = PostProcessVS;
        PixelShader = PS_CalcGraphProjection;
        RenderTarget = TexGraphProjection;
    }

    pass Graph_Lines
    {
        VertexShader = PostProcessVS;
        PixelShader = PS_CalcGraphLines;
        RenderTarget = TexGraphLines;
    }

    pass Graph_Curves
    {
        VertexShader = PostProcessVS;
        PixelShader = PS_CalcGraphCurves;
        RenderTarget = TexGraphCurves;
    }
#endif

    pass HL_Extract_And_Bilateral_H
    {
        ComputeShader = CS_HL_ExtractAndBilateralH<128, 1, 1>;
        DispatchSizeX = (APL_HL_WIDTH + 127) / 128;
        DispatchSizeY = (APL_HL_HEIGHT + 3) / 4;
        DispatchSizeZ = 1;
        GenerateMipMaps = false;
    }

    pass HL_Bilateral_V
    {
        ComputeShader = CS_HL_BilateralV<16, 16, 1>;
        DispatchSizeX = (APL_HL_WIDTH + 15) / 16;
        DispatchSizeY = (APL_HL_HEIGHT + 127) / 128;
        DispatchSizeZ = 1;
        GenerateMipMaps = false;
    }

    pass Main_Boost
    {
        VertexShader = VS_MainPass;
        PixelShader = PS_MainPass;
    }
#else
    pass SDR_OSD_Bypass
    {
        VertexShader = VS_SDR_OSD;
        PixelShader = PS_SDR_OSD;
        BlendEnable = true;
        SrcBlend = ONE;
        DestBlend = INVSRCALPHA;
        SrcBlendAlpha = ZERO;
        DestBlendAlpha = ONE;
    }
#endif
}
