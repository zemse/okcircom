pragma circom 2.2.3;

// Non-quadratic operators on signals are allowed behind `<--`.
template WitnessOps() {
    signal input a;
    signal input b;
    signal output q;
    signal output r;
    signal output s;
    signal output t;
    q <-- a \ b;
    r <-- a % b;
    s <-- (a >> 3) & 0xFF | (b << 2) ^ ~a;
    t <-- a < b ? a ** 3 : (a == b) + !b;
    a === q * b + r;
}

component main = WitnessOps();
