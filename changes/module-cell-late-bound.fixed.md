A function without a signature that stores a joined string (`dir ++ name`) in a
module-level table or cell is no longer refused when a later function or statement
stores a string with a path or host bound in the same table. Before, whether the
program checked depended on the order of the statements.
