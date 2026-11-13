pragma circom 2.2.3;

// Known asserts pass at compile time; signal asserts are left to the witness.
template AssertKnown(n) {
    signal input a;
    signal output o;
    assert(n > 2);
    assert(n * n == 9);
    var k = n \ 2;
    assert(k);
    assert(a != 7);
    o <== a * n;
}

component main = AssertKnown(3);
