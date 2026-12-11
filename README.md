**FORK SPECIFIC**

This is a modified fork of **mspeedo** shader for the G8 G85SB then updated to the MSI X36, with values for 3rd gen QDs or Peak1000 Oleds, using his original lut and data for the G8. Additional selection for the F032 series is available based on data from TFT centrals review (based on F04 and earlier with HDR mode and APL Stabilize set to High i.e. Peak1000). 


19/07/26 - 3.0 Update to rolling full frame method by mspeedo, values adjusted for TB400/Peak1000 OLEDs. Minor fixes and changes. Merged FO32 and regular into a single shader, further updates will be based on this.

27/11/26 - 4.0 Clamp highlight detail recovery to [origPQ, ceilingPQ] to fix roll-off boundary discontinuity, while preserving values for Peak 1000 panels. New highlight recovery smoothing behavior. Versions before 3.0 are considered deprecated and will be removed shortly.

03/12/26 - 4.5 Re-enabled color preserving boost limit slider. 100% = on and fixed soft knee of 0.85 (similar to checkbox), lower values scale limit only, linearly. Added a near-black toe/lift function. Use only when shadows or black levels appear crushed. Near-Black Lift: raise it to about 1–2 nits on a dark scene. You should see shadows lift while pure black stays black.

08/12/26 - 5.0 Fixed color preserving boost slider and near black lift not working. Added fixes and updates based on mspeedo's version, including neural sharpening pass and frame-gen motion smoothing as well as optimization passes for GPU workload. 4.5 is considered bugged and will be removed.

11/12/26 - 5.8 added F032 table, various fixes and changes (see below).

12/12/26 - 5.8.1 lowered decay of low-apl boost to cutoff point.

# Updates, quick explanations and changelogs

- 3.0 onwards uses a rolling full phase algorithm. 
- Color preserving toggle/slider : Limits boost to prevent over/under saturation at high APL and boost levels. Use a fixed soft knee of 0.85 but intensity/threshold can be adjusted with the slider. 100% is default.
- Highlight detail recovery : Use if you notice loss of detail when using higher boost values, keep measurement rate at 0hz for most cases, higher rates mean more cycles per second and can lead to extra gpu overhead. Increase if you notice flickering or sharp transitions when enabled.
- Per-APL boost strength is on by default, with re-tuned values that are slightly overbright without undertracking. The global slider is used only when per-APL is off.
  APL	3%	5%	7%	10%	14%	18%	22%	25%	35%	50%
  5.0	0.40	0.80	0.90	0.80	0.65	0.54	0.50	0.50	0.50	0.50
  5.8	0.30	0.50	0.55	0.50	0.45	0.40	0.38	0.36	0.34	0.34
- Cleaner UI. A collapsed Advanced group now holds the technical settings, and tooltips are on by default.
- Compensation Freeze is disabled by default (0). Increase slider to select freeze point.
- APL Measurement Rate goes up to 360 with no upper clamp in the shader.
- Selectable compensation table. A new dropdown offers two 20-anchor tables:
- Measured + Derived (Default): the original 10 measured anchors (3–50% APL) from the G8 85SB, extended to 100% with interpolation and a derived full-field point.
- FO32: built from review window readings for the FO32U2P, FO32U2 and FO32 (experimental)
* Accuracy may vary due to testing methodology, panel variances and interpolation/extrapolation margins.
- Experimental APL metric. A preprocessor define, APL_METRIC_MODE, selects Luma (the default), RGB Mean, or a MaxRGB + Mean blend with a weight slider. The OSD shows the active metric when it isn't Luma.
- Experimental lifts. Low-APL Lift and Near-Black Lift are available through preprocessor defines and are off by default.
* Near black lift should be left off unless you experience black crush in a specific game. Start with 1-2 nits range and use small values for boost.


# EOTF Boost for QD-OLED

This shader is based on the (https://github.com/mspeedo/QD-OLED-APL-FIXER) fork by **mspeedo**, which is based on the original [QD-OLED-APL-FIXER](https://github.com/DespairArdor/QD-OLED-APL-FIXER) project by **DespairArdor**.

This fork is VIBECODED.

This version is made for **QD-OLED monitors running in Peak 1000 / High Brightness mode**, and it is **modeled around the measured behavior of the specific monitor (Samsung Odyssey OLED G8 G85SB)**.

It is meant to help compensate for the stronger brightness limiting / ABL behavior that happens in this mode, especially in brighter HDR scenes.

## What this shader does

OLED displays can look very bright in small highlights, but they often get dimmer when a large part of the screen is bright at the same time.

This shader helps counter that by applying a controlled HDR brightness boost based on **real measured APL behavior**, instead of using a simple generic HDR boost.

In simple terms, the shader looks at how bright the overall scene is, then adjusts the boost based on that scene brightness level.

## Important

This shader is designed for **Peak 1000 / High Brightness mode** on **QD-OLED monitors**.

It is **not a universal preset for every display**. Even if it may still be usable on other QD-OLED screens, the built-in behavior is specifically modeled around the specific monitor.

## Monitor data used in this shader

The shader includes built-in measured brightness data for this monitor, including approximately:

- **100% screen / full field:** 252 nits
- **50% window:** 299 nits
- **25% window:** 356 nits
- **15% window:** 408 nits
- **10% window:** 465 nits

It also includes built-in APL compensation points from **3% to 50% APL** and interpolated measurements to 100% based on TFT central review data of the Aorus F032U2P.

## Recommended starting settings

These are the default settings in this release and are a good place to start (v5.0):

- **APL Input Mode:** Auto
- **APL Reference White (nits):** 1000
- **Max APL Boost Strength:** 0.40
- **Boost roll off end:** 1000
- **BT.2390 roll off shape:** 1.25
- **APL Smoothing Time (s):** 0.50

## Shader controls guide

### APL Input Mode
Choose how the shader reads HDR brightness.

- **Auto** = lets shader read pipeline and determine automatically
- **PQ Decoded Normalized** = correct for most HDR setups
- **scRGB Normalized** = only use this if your HDR pipeline is scRGB

For most users, leave this on **Auto**.

### APL Reference White (nits)
Controls how the shader judges overall scene brightness. 

- **Higher value** = boost feels more conservative
- **Lower value** = boost feels more aggressive

Default **1000** is the intended starting point for this shader.

### Max APL Boost Strength
This is the main strength slider.

- **Higher value** = stronger brightness boost
- **Lower value** = weaker effect

If you only change one setting, this is usually the first one to try. I do not recommend values above 0.4 for 1000nit content, otherwise there is too much compression of HDR input vs real monitor brightness output, which causes overblown highlights.

### Boost roll off end
This sets the **target max nits for highlight roll-off**.

For this preset, **1000 nits** is the intended starting point because it is designed for **Peak 1000 / High Brightness mode**.

- **Higher value** = brighter highlights
- **Lower value** = safer highlight control

In simple terms: this should match the HDR peak target you want the shader to roll into.

### BT.2390 roll off shape
Controls how softly or strongly bright highlights are compressed near the top end.

- **Lower value** = highlights stay brighter longer
- **Higher value** = highlights are compressed earlier

Default **1.25** is a good balanced setting.

Lower it if dark scenes start looking too lifted.

### APL Smoothing Time (s)
Controls how quickly the shader reacts when scene brightness changes.

- **Higher value** = slower, smoother changes
- **Lower value** = faster reaction

A higher value can help reduce visible brightness flicker caused by the shader when scenes change quickly.


### scRGB Signal Reference (nits)
Only matters if you use **scRGB Normalized** mode.

Most users can ignore this.

### Show APL / Metric Stats
Shows a small on-screen info display with live shader values.

This is optional and not needed for normal use.

### OSD Brightness
Changes the brightness of the on-screen info display only.

It does **not** change the shader effect itself.

## Simple tuning tips

- Want a stronger effect? Increase **Max APL Boost Strength**
- Highlights look wrong? Check **BT.2390 roll off shape** first
- Image brightness changes feel too twitchy or flickery? Increase **APL Smoothing Time**

## Using measurements from another monitor

This shader can be adapted to another **QD-OLED** if you have your own measured APL behavior.

### What data you need

For the **live boost logic**, the most important data is a **1D APL compensation LUT**:

- a list of **APL points** in percent  
  example: `3, 5, 7, 10, 14, 18, 22, 25, 35, 50`
- a matching list of **compensation values** for those APL points  
  example: `1.0, 1.35, 1.67, ...`

In this shader, those are stored in:

- `APL_POINTS`
- `COMP_APL_1D`

### What the compensation values mean

The compensation values describe how much darker the monitor measured than the requested HDR target at a given APL.

- **1.0** = no compensation needed
- **Higher than 1.0** = the monitor dimmed more, so the shader boosts more

### If you only have a larger 2D measurement table

This shader’s live path does **not** use the full 2D table directly.

Instead, it uses a **collapsed 1D LUT** made from one representative value per APL row.

So if you measured another monitor with a 2D table, the easiest way to adapt this shader is:

1. Keep your chosen APL points
2. Pick one representative compensation value for each APL row
3. Replace the values in `COMP_APL_1D`
4. Keep the values in ascending APL order
5. Make sure both arrays have the same number of entries

### Minimum changes needed for another monitor

For basic retuning, you only need to replace:

- `APL_POINTS`
- `COMP_APL_1D`
- `COMP_MAX`

That is enough to change the shader’s live APL-based boosting behavior.

### Optional extra data

The shader also contains built-in full-field / window measurement data for specific monitor:

- **100% window**
- **50% window**
- **25% window**
- **15% window**
- **10% window**

These are useful if you also want the built-in model or graph overlays to better match another monitor.

But for simple live retuning, the main thing you need is the **1D APL LUT**.

## Graphs

This shader can also include an optional **APL EOTF debug graph**.

The graph is only for analysis and tuning. It is not needed for normal use.

It can show:

- a normal **APL-based curve view** for a selected APL value
- or a **window projection view** using the built-in **100%, 50%, 25%, 15%, or 10%** window measurements


## Final note

This shader is designed for **QD-OLED Peak 1000 / High Brightness mode**, and this specific preset is modeled around the specific monitor and interpolated for 20 anchor points.

It is not meant as a one-size-fits-all HDR preset, but it can be adapted for other displays if you have matching measured APL data.


