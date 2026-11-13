pragma circom 2.2.3;

// Header orders, several symbols per declaration and inline initializers.
template Headers() {
    input signal a;
    signal input b, c;
    output signal o1;
    signal output o2, o3;
    signal m <== a * b;
    signal w <-- c * c;
    signal p, q;
    w === c * c;
    p <== m + 1;
    q <== p * c;
    o1 <== q;
    o2 <== w + m;
    o3 <== a - b;
}

component main = Headers();
