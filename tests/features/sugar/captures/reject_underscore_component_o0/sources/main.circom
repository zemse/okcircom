pragma circom 2.2.3;

// '_' takes arithmetic values, not components.
template Mul() {
    signal input y;
    signal input x;
    signal output o;
    o <== x * y;
}

template T() {
    signal input a;
    signal output o;
    component m = Mul();
    m.x <== a;
    m.y <== a;
    _ <== m;
    o <== m.o;
}

component main = T();
