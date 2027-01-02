A data type's field that holds nothing of the type's effect parameter, such as
`Tag (Unit -> <e> Unit)` where `data Tag a = Tag Int`, no longer counts when the
compiler works out which effects every value of the type performs beside `e`. A
function that wrongly claimed to perform only `e` for such a type is now refused,
and one that says so correctly is accepted.
