A local function is now held to the type it is written under, as a function with
a signature is. `let g : (r : String) -> <FileRead r> T = r => listDir "out"` was
accepted where the function around it performs as much; it is refused at `g`. Write
the row the body performs, or leave the type off.
