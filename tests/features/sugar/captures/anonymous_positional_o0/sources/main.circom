pragma circom 2.2.3;

// Positional inputs bind in declaration order and assign in name order; nested anonymous
// components and two calls on one line get distinct line and offset names.
template Mul() {
    signal input y;
    signal input x;
    signal output o;
    o <== x * y + y;
}

template Scale(k) {
    signal input in;
    signal output out;
    out <== k * in;
}

template AnonymousPositional(n) {
    signal input a;
    signal input b;
    signal input c;
    signal output o;
    signal output p;
    signal output q;
    o <== Mul()(a, Mul()(b, c));
    signal s <== Scale(n)(a); signal t <== Scale(n + 1)(b);
    if (n > 1) {
        p <== Mul()(s, t);
    } else {
        p <== s;
    }
    q <== Scale(3)(Mul()(p, c));
}

component main {public [b]} = AnonymousPositional(2);
