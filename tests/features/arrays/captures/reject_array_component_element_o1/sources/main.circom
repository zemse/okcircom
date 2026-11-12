pragma circom 2.2.3;

// A component as an inline array element (T2034).
template Copy() {
    signal input x;
    signal output y;
    y <== x;
}

template RejectArrayComponentElement() {
    signal input a;
    signal output o;
    component c = Copy();
    var v[1] = [c];
    c.x <== a;
    o <== c.y;
}

component main = RejectArrayComponentElement();
