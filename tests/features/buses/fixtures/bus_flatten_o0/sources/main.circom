pragma circom 2.2.3;

// A bus input and output flatten field by field in declaration order; a whole-bus `<==` pairs the
// fields in name order.
bus Point() {
    signal y;
    signal x;
}

template BusFlatten() {
    Point input p;
    Point output q;
    signal output s;
    q <== p;
    s <== p.x * p.y;
}

component main = BusFlatten();
