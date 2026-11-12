pragma circom 2.2.3;

// Creating a component one past the end of its array.
template Copy() {
    signal input x;
    signal output y;
    y <== x;
}

template RejectComponentArrayOutOfBounds() {
    signal input a;
    signal output o;
    component c[2];
    c[2] = Copy();
    o <== a;
}

component main = RejectComponentArrayOutOfBounds();
