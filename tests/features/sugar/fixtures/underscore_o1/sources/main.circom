pragma circom 2.2.3;

// `_` evaluates its value and adds no constraint, whatever the operator.
template Square() {
    signal input in;
    signal output out;
    out <== in * in;
}

template Underscore() {
    signal input a;
    signal input b;
    signal output o;
    _ <== a * b;
    _ <-- a * b * a;
    _ = a + b;
    a * b ==> _;
    (_, _) <== (a, b);
    component s = Square();
    s.in <== a;
    _ <== s.out;
    _ <== Square()(b);
    o <== s.out + b;
}

component main = Underscore();
