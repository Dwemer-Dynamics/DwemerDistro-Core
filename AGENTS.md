# DwemerDistro Core agent rules

## Design Core features globally

- Core serves every product and custom mod. Design Core changes so any product or mod can use them without a Core change per product.
- Do not hard-code one product or mod in Core. Do not add per-product lists, verbs or special cases.
- Let each product declare what it needs, for example in its custom mod release manifest, and have Core act on that declaration.
- Product-specific logic belongs in that product's server repo.
- Check before opening a Core PR: if adding the next product would need another Core change, redesign it as a global feature first.
