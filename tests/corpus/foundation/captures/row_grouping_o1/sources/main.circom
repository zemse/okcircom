pragma circom 2.2.3;

template RowGrouping() {
    signal input a;
    signal input b;
    signal input c;
    signal output o[6];
    signal t[4];
    signal u[6];
    t[0] <== a * b;
    o[0] <== t[0] + c;
    t[1] <== 4;
    t[2] <== t[1] * a;
    o[1] <== t[2] * b;
    t[3] <== c;
    o[2] <== t[3] * t[3];
    o[3] <== a + b + c;
    o[4] <== o[3] * o[0];
    o[5] <== 2 * o[3] - t[2];
    // Interleaved linear, constant and nonlinear rows.
    for (var i = 0; i < 6; i++) {
        if (i % 3 == 0) {
            u[i] <== a + i;
        } else if (i % 3 == 1) {
            u[i] <== u[i - 1] * b;
        } else {
            u[i] <== i;
        }
    }
    u[5] * u[4] === u[3] + o[5];
}

component main = RowGrouping();
