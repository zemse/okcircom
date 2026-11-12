pragma circom 2.2.3;

// Named inputs in any order, several outputs as a tuple, ignored outputs and anonymous
// components in tuple declarations and variable initializers.
template Pair(k) {
    signal input b;
    signal input a;
    signal output hi;
    signal output lo;
    hi <== a * b + k;
    lo <== a - b;
}

template Mul() {
    signal input y;
    signal input x;
    signal output o;
    o <== x * y;
}

template AnonymousNamed() {
    signal input a;
    signal input b;
    signal output p;
    signal output q;
    signal output r;
    (p, q) <== Pair(5)(a <== b, b <== a);
    signal t;
    (t, _) <== Pair(7)(b <== a * a, a <== b);
    signal output (h, l) <== Pair(1)(t, p);
    _ <== Mul()(x <== h, y <== l);
    var v = Mul()(y <== a, x <== q);
    r <== v + t;
}

component main = AnonymousNamed();
