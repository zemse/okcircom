pragma circom 2.2.3;

// The calls of both arms of an inline switch move before the statement, so the witness runs both; its
// condition stays. A switch whose condition is known at compile time and that always computed one value
// becomes that value, calls and all.
function h(n) { log("h", n); return n + 1; }
function arms(x) { var s = x == 1 ? h(7) : h(8); return s; }
function decided(x) { var r = (2 == 1) ? h(5) + 1 : h(x) + 2; return r; }

template MovedSwitchArms() {
    signal input i;
    signal output o[8];
    o[0] <-- (i == 1) ? h(10) : h(11);
    o[1] <-- h(i == 1 ? h(12) : h(13));
    o[2] <-- h(14) + (i == 1 ? h(15) : h(16));
    o[3] <-- arms(i);
    o[4] <-- decided(i);
    o[5] <-- (1 == 1) ? h(20) : h(21);
    o[6] <-- i + ((1 == 1) ? h(22) : h(23));
    var v = (1 == 1) ? h(24) : h(25);
    o[7] <-- v + i;
}

component main = MovedSwitchArms();
