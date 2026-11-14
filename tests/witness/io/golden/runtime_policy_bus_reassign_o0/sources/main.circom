pragma circom 2.2.3;

// `o[i].y[0]` then `o[i].y[1 - i]` with i = 1 store `o[1].y[0]` twice at run time; the reference keeps
// the second value and leaves the bus fields never assigned zero.
bus P() {
    signal x;
    signal y[2];
}

template Reassign() {
    signal input i;
    signal input v;
    output P() o[2];
    for (var k = 0; k < 2; k++) {
        o[k].x <-- v + k;
    }
    o[i].y[0] <-- v;
    o[i].y[1 - i] <-- v + 5;
}

component main = Reassign();
