pragma circom 2.2.3;

// An array template argument holding a signal (T20461).
template Scale(v) {
    signal input x;
    signal output y;
    y <== x * v[0];
}

template RejectArrayUnknownTemplateArg() {
    signal input a;
    signal output o;
    component c = Scale([a, 1]);
    c.x <== a;
    o <== c.y;
}

component main = RejectArrayUnknownTemplateArg();
