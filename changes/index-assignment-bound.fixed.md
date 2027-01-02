`a[i] := "cfg/b"` keeps the bound of the text when the array's elements are
declared with one (`Array (String @FileRead "cfg/*")`). It was refused as if
nothing were known about the text. Two rows that differ only in an authority
still to be solved are now solved instead of refused.
