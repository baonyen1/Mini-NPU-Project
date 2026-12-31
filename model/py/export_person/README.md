# person_crop export

INT8 network that decides whether a pre-cut 64x64 grey crop shows a person. Trained by the team on crops of
COCO 2017 (one run, seed 0), exported 2026-12-27, frozen by spec D35. It does not find people in a larger image.

- `l<n>_weight.mem`, `l<n>_bias.mem`: row-major [out][in], same format as `../export`
- `requant.json`: `M`, `S` per hidden layer; `manifest.json`: shapes, accuracy, SHA-256
- `testvec_input.mem`, `testvec_expected.npz`: 100 test crops with every activation and the logits

Each input is stored as 64 patches of 8x8 pixels with the patches in Z order, so the four patches the next
layer joins are neighbours in memory. The last layer has 2 real outputs, padded to 4.

Accuracy on the 4,780 test crops: fp32 80.02 %, INT8 79.85 % (`manifest.json`). The COCO images belong to
their photographers on Flickr; the annotations are CC BY 4.0. Cite COCO in the report.
