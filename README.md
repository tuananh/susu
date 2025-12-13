# susu

[Object-capability model](https://en.wikipedia.org/wiki/Object-capability_model) sudo style. Zig port of [capsudo](https://github.com/kaniini/capsudo).

## Build

```
$ zig build
```

## Example

`echo` capability:

```
$ ./zig-out/bin/susud -s ./echo-capability echo
$ chown anh:anh ./echo-capability
$ ./zig-out/bin/susu -s ./echo-capability hello
hello
```
