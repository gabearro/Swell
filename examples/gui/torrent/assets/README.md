# CPS Torrent app icon

[AppIcon.png](AppIcon.png) is the transparent master. Two folded silver
arrows represent downloading and seeding. The pattern at the ends of the
folds represents pieces of a file. The graphite tile and metal surfaces
are part of the artwork.

Both the Xcode project and the standalone build use [AppIcon.icns](AppIcon.icns).
Run `scripts/build_icon.sh` from the repository root to regenerate its ten
representations, from 16 × 16 through 512 × 512 at 1× and 2× scale.

The built-in image generation tool created the artwork in two passes.
The second pass used the first image as its reference. The PNG master
keeps the original resolution of the artwork with transparent padding
adjusted to center the tile on the macOS icon grid. The tile spans
824 × 824 pixels in the 1024 × 1024 representation.

## Generation prompt

```text
Use case: logo-brand
One exquisite macOS 27 application icon for CPS Torrent, a peer-to-peer file transfer utility. Monochrome. The design has the understated precision and class of an Apple Pro application, the quiet feeling of black anodized aluminum and a single folded piece of light silver metal.
Design an original iconic mark for two-way transfer. On a near-black graphite macOS squircle, form a pair of opposed, offset, angular folded metal arrows in tight visual harmony, one flowing downward on the left and one upward on the right. Two precisely matched angular paths with broad stems and elegantly folded ends. Each is a simple folded wide ribbon with a single acute diagonal fold and a luminous silvery face. Opposing arrowheads. They interlock around a single clean dark diagonal space with a touch of rotational symmetry. One striking, compact, sculptural silhouette, feels like a custom abstract monogram. Clean angular cuts and slight corner rounding. No extra strokes or separate glyphs. Generous negative space. Bold enough to be crystal clear at 16 pixels.
Materials: the highlights and shadow faces are created ONLY by the folds. Bright snow-silver matte faces, shadowed titanium-gray returns, narrow white glints at the creases and a soft, short ambient occlusion shadow underneath. Straight, broad flat surfaces. Pure neutral grayscale, absolutely no blue, saturation or colored reflections. Beautiful near-black graphite tile, lifted dark charcoal at the top fading to ink at the lower edge with a restrained hairline of reflected studio light on the upper edge. Clean and calm. No ornamental outlines, no chrome, no exaggerated bevels, plastic shine, bubbles, neon effects, lens flares or textures.
Strict geometry: front-facing flat orthographic view dead center, no tilt. The mark is centered on both axes at 61 percent of the tile's width and height. The dark continuous-corner tile is a square with the precise soft squircle geometry of a Mac app, occupying 81% of the square image width and height. Equal optical margins around the mark. Outside the tile leave clean, even transparent alpha margins of 9.5% on all four sides. Very slight soft contact shadow only. Single 1:1 PNG icon cutout, no surrounding scene or background. No text, letters, badges, words, watermark, UI or multiple variants.
```

## Refinement prompt

```text
Use case: precise-object-edit
Edit the supplied finished macOS app icon. Keep this exact composition, both arrow silhouettes, the diagonal negative space, their directions, folds, graphite squircle, palette, 1:1 square canvas and even transparent margins. Preserve the exceptionally restrained native macOS appearance. No blue or other color. Do not zoom the icon.
Refine the two folded aluminum ribbons with a specific detail about BitTorrent. On the two SHORT diagonal tail faces only (upper-left sloping flap and matching lower-right flap), introduce a precise, beautifully aligned pattern of machined flat square pieces JUST at their free cut ends. Each tail is made of a handful of individually fitted little satin-silver tiles following the exact perspective of the flap, like aluminum links in a very fine watch bracelet. Let this pattern merge smoothly into the solid continuous metal toward the bend. About three pieces across the depth of each flap and four along the length at most. Adjacent small silver plates subtly differ in gray tone and catch the light independently across fine clean dark precision-cut seams. A quiet visual metaphor for pieces assembling into a file. Mirror the craftsmanship consistently under 180 degree rotation. The silhouette stays whole. Preserve both large bright continuous arrowheads and the entire straight stem section of both arrows as clean, uninterrupted, softly reflective silver. Sharpen the narrow light glint at the two curved bends and give the broad bright metal surfaces just the subtle silky finish of microbrushed titanium. The mood is high-end industrial design, balanced, tactile, quiet. Keep the existing near-black graphite rounded square and the soft cast shadows.
No pixels floating outside the symbol, no falling particles, no extra shapes or arrows, no dots, no outlines around the tile, no cartoon gloss, no screws, no lettering or numbers, no mockup. A single professional Mac icon with genuine transparent alpha around the tile, as in the input.
```
