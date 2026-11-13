pragma circom 2.2.3;

// Input-dependent run-time checks: an `assert` in a child and a `===` on a hint in main.
template Inverse() {
    signal input x;
    signal output y;
    assert(x != 0);
    y <-- 1 / x;
    y * x === 1;
}

template Checks() {
    signal input x;
    signal input h;
    signal output y;
    signal output z;
    component inverse = Inverse();
    inverse.x <== x;
    y <== inverse.y;
    z <-- h * 2;
    z === 2 * h + x - 1;
}

component main = Checks();
