An update of one constructor by a dotted path, such as `Rect { s | size.w = 4 }`,
is accepted when other constructors of the type do not have the field, or have it
with another type. The path is read as the field of the constructor written. The
value updated must still be a name bound by a pattern of that constructor, as in
`s@(Rect { ... })`.
