Errors about code written as Rust or JavaScript writes it now say what to write
here. `data Shape = Circle f64` names `Float`, `println!("hi")` is told to drop
the `!`, `main() {` is told that a definition has no braces, `await` is told
that a call answers where it stands, and `Shape::Circle` is told to write
`Circle`. A name in snake case, such as `to_upper`, is now looked up as
`toUpper`.
