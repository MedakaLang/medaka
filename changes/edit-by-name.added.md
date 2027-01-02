Two new codemods edit a declaration by its name. `medaka codemod delete-decl
--name f,g` deletes declarations with their signatures and the comments above
them, and `medaka codemod replace-decl --name f --text <source>` puts other
source in the place of one. Like the other codemods, they change a file only
with `--write`.
