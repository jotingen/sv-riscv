# RTL formatting

- Use three spaces per indentation level, not tab characters.
- Put the first operand of a multiline assignment on the line after `=`.
- Put operators and opening parentheses at the front of continuation lines;
  align an optional negation in the third character position.

For example:

```systemverilog
assign enabled =
     ready
   & ~stalled
   & (  valid
      | retry
     );
```
