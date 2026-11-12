pragma circom 2.2.3;

// `parallel` on templates, calls and anonymous components only steers code generation.
template parallel Square() {
    signal input in;
    signal output out;
    out <== in * in;
}

template Add() {
    signal input l;
    signal input r;
    signal output out;
    out <== l + r;
}

template parallel Parallel() {
    signal input a;
    signal input b;
    signal output o;
    signal output p;
    component s = parallel Square();
    s.in <== a;
    component t;
    t = parallel Add();
    t.l <== s.out;
    t.r <== b;
    o <== parallel Square()(t.out);
    p <== parallel Add()(r <== o, l <== b);
}

component main = Parallel();
